//! Plans a recursive download without fetching file contents.

const std = @import("std");
const builtin = @import("builtin");
const heap = @import("../heap.zig");
const tree = @import("tree.zig");
const SwarmFolder = @import("swarm.zig").SwarmFolder;
const codec = @import("../storage/mod.zig").dag.codec;

pub const max_files = 100_000;
pub const max_depth = 64;
pub const max_dirs = 100_000;
const max_path_bytes = 64 * 1024 * 1024;
pub const Cancel = ?*const std.atomic.Value(bool);

pub const File = struct {
    rel_path: []const u8,
    cid: [32]u8,
    author: ?[32]u8 = null,
    size: u64,
};

pub const Walk = struct {
    files: []const File,
    dirs: []const []const u8,
    skipped: []const []const u8,
};

pub fn checkCanceled(cancel: Cancel) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}

/// Checks a name before passing it to the local filesystem.
pub fn validName(name: []const u8) bool {
    checkName(name, builtin.os.tag) catch return false;
    return true;
}

fn checkName(name: []const u8, os: ?std.Target.Os.Tag) !void {
    if (!codec.isValidName(name)) return error.InvalidName;
    if (os == .windows and !validWindowsName(name)) return error.UnsupportedName;
}

fn validWindowsName(name: []const u8) bool {
    // Win32 can normalize trailing dots/spaces and interpret colons as streams.
    if (!std.unicode.wtf8ValidateSlice(name) or
        std.mem.indexOfAny(u8, name, ":<>|\"?*") != null or
        name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |byte| if (byte < 32) return false;
    const stem = std.mem.trimEnd(u8, name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(stem, reserved)) return false;
    }
    if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        const suffix = stem[3..];
        if (suffix.len == 1 and std.ascii.isDigit(suffix[0])) return false;
        for ([_][]const u8{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, suffix, digit)) return false;
    }
    return true;
}

/// Uses slash-separated paths regardless of the local separator.
pub fn validatePath(path: []const u8, last_is_dir: bool) !void {
    return validatePathForOs(path, last_is_dir, builtin.os.tag);
}

fn validatePathForOs(path: []const u8, last_is_dir: bool, os: ?std.Target.Os.Tag) !void {
    var parts = std.mem.splitScalar(u8, path, '/');
    var unsupported = false;
    var depth: usize = 0;
    while (parts.next()) |name| {
        checkName(name, os) catch |err| switch (err) {
            error.UnsupportedName => unsupported = true,
            else => return err,
        };
        depth += 1;
        if (depth > max_depth + @as(usize, @intFromBool(!last_is_dir))) return error.FolderTooDeep;
    }
    if (unsupported) return error.UnsupportedName;
}

/// The swarm manifest is flat, so it only needs one pass under its lock.
pub fn walkSwarm(arena: std.mem.Allocator, swarm: *SwarmFolder, dir: []const u8) !Walk {
    return walkSwarmCancelable(arena, swarm, dir, null);
}

pub fn walkSwarmCancelable(arena: std.mem.Allocator, swarm: *SwarmFolder, dir: []const u8, cancel: Cancel) !Walk {
    if (dir.len != 0) try validatePathForOs(dir, true, null);
    var scratch = std.heap.ArenaAllocator.init(heap.gpa);
    defer scratch.deinit();
    const items = try swarm.listDownloadUnder(scratch.allocator(), dir, max_files + max_dirs);
    const prefix_len = if (dir.len == 0) 0 else dir.len + 1;
    var files: std.ArrayList(File) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var file_count: usize = 0;
    var dir_count: usize = 0;
    for (items) |item| {
        try checkCanceled(cancel);
        const path = item.path[prefix_len..];
        try countEntry(item.dir, &file_count, &dir_count);
        validatePath(path, item.dir) catch |err| switch (err) {
            error.UnsupportedName => {
                try skipped.append(arena, try arena.dupe(u8, path));
                continue;
            },
            else => return err,
        };
        if (item.dir) {
            try dirs.append(arena, try arena.dupe(u8, path));
        } else {
            // A live file entry always has both; a manifest without them is damaged.
            const cid = item.cid orelse return error.InvalidManifest;
            const author = item.author_id orelse return error.InvalidManifest;
            try files.append(arena, .{ .rel_path = try arena.dupe(u8, path), .cid = cid, .author = author, .size = item.size });
        }
    }
    return .{ .files = files.items, .dirs = dirs.items, .skipped = skipped.items };
}

/// Fetches each shared directory through the peer's loader. Directories
/// have their own bound so an all-directory tree can't grow the stack forever.
pub fn walkShare(arena: std.mem.Allocator, loader: tree.Loader, root_dir_cid: tree.Cid) !Walk {
    return walkShareCancelable(arena, loader, root_dir_cid, null);
}

pub fn walkShareCancelable(arena: std.mem.Allocator, loader: tree.Loader, root_dir_cid: tree.Cid, cancel: Cancel) !Walk {
    return walkShareWithLimits(arena, loader, root_dir_cid, cancel, builtin.os.tag, max_path_bytes);
}

fn walkShareWithLimits(arena: std.mem.Allocator, loader: tree.Loader, root_dir_cid: tree.Cid, cancel: Cancel, os: std.Target.Os.Tag, path_budget: usize) !Walk {
    const Dir = struct { cid: tree.Cid, path: []const u8, depth: usize };
    const scratch = heap.gpa;
    var pending: std.ArrayList(Dir) = .empty;
    defer pending.deinit(scratch);
    try pending.append(scratch, .{ .cid = root_dir_cid, .path = "", .depth = 0 });
    var files: std.ArrayList(File) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var file_count: usize = 0;
    var dir_count: usize = 0;
    var remaining_path_bytes = path_budget;
    for (0..max_dirs + 1) |_| {
        try checkCanceled(cancel);
        const dir = pending.pop() orelse break;
        const listing = try tree.listDir(scratch, loader, &dir.cid);
        defer listing.deinit();
        for (listing.entries) |e| {
            try checkCanceled(cancel);
            const is_dir = e.kind == .dir;
            if (is_dir and dir.depth == max_depth) return error.FolderTooDeep;
            try countEntry(is_dir, &file_count, &dir_count);
            const supported = if (checkName(e.name, os)) true else |err| switch (err) {
                error.UnsupportedName => false,
                else => return err,
            };
            try spendPathBytes(&remaining_path_bytes, dir.path, e.name);
            const path = if (dir.path.len == 0)
                try arena.dupe(u8, e.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir.path, e.name });
            if (!supported) {
                try skipped.append(arena, path);
                continue;
            }
            if (is_dir) {
                try dirs.append(arena, path);
                try pending.append(scratch, .{ .cid = e.cid, .path = path, .depth = dir.depth + 1 });
            } else {
                try files.append(arena, .{ .rel_path = path, .cid = e.cid, .size = e.size });
            }
        }
    }
    return .{ .files = files.items, .dirs = dirs.items, .skipped = skipped.items };
}

fn countEntry(is_dir: bool, files: *usize, dirs: *usize) !void {
    const count: *usize, const limit: usize = if (is_dir) .{ dirs, max_dirs } else .{ files, max_files };
    if (count.* == limit) return error.FolderTooLarge;
    count.* += 1;
}

fn spendPathBytes(remaining: *usize, dir: []const u8, name: []const u8) !void {
    const bytes = dir.len + @intFromBool(dir.len != 0) + name.len;
    if (bytes > remaining.*) return error.FolderTooLarge;
    remaining.* -= bytes;
}

test "swarm download walks only the requested subtree and keeps empty directories" {
    const testing = std.testing;
    const Fixture = @import("test_fixture.zig").Fixture(SwarmFolder);
    var fixture: Fixture = undefined;
    try fixture.open(7, "Desk");
    defer fixture.close();
    const swarm = fixture.folder;
    const nested = try swarm.putBytes("Trip/day 1/photo.jpg", "jpg", null);
    _ = try swarm.putBytes("Trip2/other.jpg", "other", null);
    try swarm.makeDir("Trip", "empty");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try walkSwarm(arena.allocator(), swarm, "Trip");
    try testing.expectEqual(@as(usize, 1), result.files.len);
    try testing.expectEqualStrings("day 1/photo.jpg", result.files[0].rel_path);
    try testing.expectEqual(nested.cid, result.files[0].cid);
    try testing.expectEqual(@as(u64, 3), result.files[0].size);
    try testing.expectEqual(@as(usize, 1), result.dirs.len);
    try testing.expectEqualStrings("empty", result.dirs[0]);
    try testing.expectEqual(@as(usize, 0), (try walkSwarm(arena.allocator(), swarm, "Trip/empty")).files.len);
    try testing.expectEqual(@as(usize, 2), (try walkSwarm(arena.allocator(), swarm, "")).files.len);
    try testing.expectError(error.FileNotFound, walkSwarm(arena.allocator(), swarm, "Missing"));
    try testing.expectError(error.NotADirectory, walkSwarm(arena.allocator(), swarm, "Trip2/other.jpg"));
}

const MemoryLoader = struct {
    blocks: []const []const u8,

    fn loader(self: *MemoryLoader) tree.Loader {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, cid: *const tree.Cid, allocator: std.mem.Allocator) ![]u8 {
        const self: *MemoryLoader = @ptrCast(@alignCast(ctx));
        if (cid[0] >= self.blocks.len) return error.BlockNotFound;
        return allocator.dupe(u8, self.blocks[cid[0]]);
    }
};

test "share download walks nested directories and keeps empty directories" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root_cid = [_]u8{0} ** 32;
    const day_cid = [_]u8{1} ** 32;
    const empty_cid = [_]u8{2} ** 32;
    const file_cid = [_]u8{3} ** 32;
    const root = try codec.encodeDir(a, &.{
        .{ .kind = .dir, .name = "day", .cid = &day_cid, .size = 0, .mtime = 0 },
        .{ .kind = .dir, .name = "empty", .cid = &empty_cid, .size = 0, .mtime = 0 },
    });
    const day = try codec.encodeDir(a, &.{
        .{ .kind = .file, .name = "note.txt", .cid = &file_cid, .size = 12, .mtime = 0 },
    });
    const empty = try codec.encodeDir(a, &.{});
    var memory: MemoryLoader = .{ .blocks = &.{ root, day, empty } };
    const result = try walkShare(a, memory.loader(), root_cid);
    try testing.expectEqual(@as(usize, 1), result.files.len);
    try testing.expectEqualStrings("day/note.txt", result.files[0].rel_path);
    try testing.expectEqual(file_cid, result.files[0].cid);
    try testing.expectEqual(@as(u64, 12), result.files[0].size);
    try testing.expectEqual(@as(usize, 2), result.dirs.len);
    try testing.expectEqualStrings("empty", result.dirs[1]);
}

test "share download rejects hostile encoded names and a tree beyond the depth limit" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = [_]u8{0} ** 32;
    for ([_][]const u8{ "..", "a/b" }) |bad| {
        const name = try a.alloc(u8, bad.len);
        @memset(name, 'x');
        const bytes = try codec.encodeDir(a, &.{
            .{ .kind = .file, .name = name, .cid = &root, .size = 0, .mtime = 0 },
        });
        @memcpy(bytes[bytes.len - bad.len ..], bad);
        var memory: MemoryLoader = .{ .blocks = &.{bytes} };
        // The DAG decoder rejects the peer's block before returning a listing.
        try testing.expectError(error.InvalidName, walkShare(a, memory.loader(), root));
    }
    const bytes = try codec.encodeDir(a, &.{
        .{ .kind = .dir, .name = "nested", .cid = &root, .size = 0, .mtime = 0 },
    });
    var memory: MemoryLoader = .{ .blocks = &.{bytes} };
    try testing.expectError(error.FolderTooDeep, walkShare(a, memory.loader(), root));
    try testing.expectError(error.InvalidName, validatePath("sub/../outside", false));
    try testing.expectError(error.InvalidName, validatePath("sub//file", false));
}

test "share download budgets the full paths of both files and directories" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root_cid = [_]u8{0} ** 32;
    const sub_cid = [_]u8{1} ** 32;
    const root = try codec.encodeDir(a, &.{
        .{ .kind = .dir, .name = "sub", .cid = &sub_cid, .size = 0, .mtime = 0 },
    });
    const sub = try codec.encodeDir(a, &.{
        .{ .kind = .file, .name = "a", .cid = &root_cid, .size = 0, .mtime = 0 },
    });
    var memory: MemoryLoader = .{ .blocks = &.{ root, sub } };
    try testing.expectError(error.FolderTooLarge, walkShareWithLimits(a, memory.loader(), root_cid, null, .linux, 7));
    const result = try walkShareWithLimits(a, memory.loader(), root_cid, null, .linux, 8);
    try testing.expectEqualStrings("sub/a", result.files[0].rel_path);
}

test "share download skips local-only names but rejects invalid encoded names" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root_cid = [_]u8{0} ** 32;
    const missing_cid = [_]u8{1} ** 32;
    const unsupported = try codec.encodeDir(a, &.{
        .{ .kind = .dir, .name = "LPT²", .cid = &missing_cid, .size = 0, .mtime = 0 },
        .{ .kind = .file, .name = "safe", .cid = &missing_cid, .size = 0, .mtime = 0 },
        .{ .kind = .file, .name = "time:00", .cid = &missing_cid, .size = 0, .mtime = 0 },
    });
    var memory: MemoryLoader = .{ .blocks = &.{unsupported} };
    const result = try walkShareWithLimits(a, memory.loader(), root_cid, null, .windows, max_path_bytes);
    try testing.expectEqual(@as(usize, 1), result.files.len);
    try testing.expectEqualStrings("safe", result.files[0].rel_path);
    try testing.expectEqual(@as(usize, 2), result.skipped.len);
    try testing.expectEqualStrings("LPT²", result.skipped[0]);
    try testing.expectEqualStrings("time:00", result.skipped[1]);

    const invalid = try a.dupe(u8, unsupported);
    @memcpy(invalid[invalid.len - 7 ..], "a/bcdef");
    memory.blocks = &.{invalid};
    try testing.expectError(error.InvalidName, walkShareWithLimits(a, memory.loader(), root_cid, null, .windows, max_path_bytes));
    try testing.expectError(error.InvalidName, validatePathForOs("time:00/../safe", false, .windows));
}
