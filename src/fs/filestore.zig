//! Shared files' leaf blocks, served from the files themselves. A shared
//! folder is not copied into the block store: the scanner records where
//! each leaf's bytes sit (file, offset, length: file_index.zig) and only the
//! small parent and dir blocks are stored. The StorageEngine asks here for
//! blocks it has no file for (StorageEngine.External), so peers fetch shared
//! files with the same GET_BLOCK as anything else.
//!
//! Bytes are re-hashed on every read: a file edited since the scan no
//! longer matches its recorded CIDs and reads as missing, never as wrong
//! data. The next rescan records the new content.

const std = @import("std");
const storage = @import("../storage/mod.zig");
const codec = storage.dag.codec;
const file_index = @import("file_index.zig");
const FileIndex = file_index.FileIndex;
const ScanCache = @import("scan_cache.zig").ScanCache;

pub const Cid = codec.Cid;
pub const Leaf = file_index.Leaf;

/// One share: its index, and what the scanner keeps with it between scans.
pub const Table = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    /// The folder, as it is opened.
    path: []const u8,
    /// The same without a separator at its end ("C:" for a whole drive):
    /// what paths in it are made from. Part of `path`.
    root: []const u8,
    /// Of the Share it was made for (shares.zig).
    generation: u64,
    index: FileIndex,

    // Only the scanner's thread touches these.
    /// Null: not opened yet, or another share of the same folder has it.
    cache: ?ScanCache = null,
    /// Its last scan's number; see scan.zig. 0 stands for "no scan".
    scans: u32 = 0,

    /// A scan is using it. Guarded by Filestore.guard.
    scanning: bool = false,
    /// No longer shared, while a scan was using it: the scan is to end.
    gone: std.atomic.Value(bool) = .init(false),

    fn create(allocator: std.mem.Allocator, guard: *file_index.Guard, name: []const u8, path: []const u8, generation: u64) !*Table {
        const self = try allocator.create(Table);
        errdefer allocator.destroy(self);
        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);
        const folder = try allocator.dupe(u8, path);
        errdefer allocator.free(folder);
        var end = path.len;
        while (end > 0 and std.fs.path.isSep(path[end - 1])) end -= 1;
        const root = folder[0..end];
        self.* = .{ .allocator = allocator, .name = owned, .path = folder, .root = root, .generation = generation, .index = try .init(allocator, guard, root) };
        return self;
    }

    /// Of a table no longer in the Filestore. A big one takes a moment: call
    /// it without locks.
    pub fn destroy(self: *Table) void {
        if (self.cache) |*c| c.close();
        self.index.deinit();
        self.allocator.free(self.path);
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }
};

pub const Filestore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// One per share.
    tables: std.ArrayList(*Table) = .empty,
    /// Guards `tables` and what readers see of every index.
    guard: file_index.Guard = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Filestore {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Filestore) void {
        for (self.tables.items) |table| table.destroy();
        self.tables.deinit(self.allocator);
    }

    /// The table of a share, made if there is none, for a scan: it stays
    /// valid until `release`, even if the share is removed meanwhile. The
    /// caller serializes this with registration and removal.
    pub fn prepare(self: *Filestore, share: []const u8, path: []const u8, generation: u64) !*Table {
        const known = blk: {
            self.guard.mutex.lock();
            defer self.guard.mutex.unlock();
            break :blk self.find(share);
        };
        // Without the lock: an index takes it itself to add its root.
        const table = known orelse try Table.create(self.allocator, &self.guard, share, path, generation);
        errdefer if (known == null) table.destroy();
        std.debug.assert(table.generation == generation and !table.scanning);
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        if (known == null) try self.tables.append(self.allocator, table);
        table.scanning = true;
        return table;
    }

    pub fn release(self: *Filestore, table: *Table) void {
        const gone = blk: {
            self.guard.mutex.lock();
            defer self.guard.mutex.unlock();
            table.scanning = false;
            // Asked under the lock: from here on `detach` hands it out.
            break :blk table.gone.load(.acquire);
        };
        if (gone) table.destroy();
    }

    /// Stops serving a share. The caller destroys what this returns; nothing
    /// if a scan is using it, which then ends and does it.
    pub fn detach(self: *Filestore, share: []const u8) ?*Table {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        for (self.tables.items, 0..) |table, i| {
            if (!std.mem.eql(u8, table.name, share)) continue;
            _ = self.tables.orderedRemove(i);
            self.guard.revision +%= 1;
            table.gone.store(true, .release);
            return if (table.scanning) null else table;
        }
        return null;
    }

    /// Caller holds the guard's mutex.
    fn find(self: *const Filestore, share: []const u8) ?*Table {
        for (self.tables.items) |table| if (std.mem.eql(u8, table.name, share)) return table;
        return null;
    }

    /// How another share has the same files as `table`, if one does.
    pub const Overlap = enum { none, some, same_cache };

    pub fn overlap(self: *Filestore, table: *const Table) Overlap {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        var found: Overlap = .none;
        for (self.tables.items) |other| {
            if (other == table) continue;
            const inside = table.index.below(other.root);
            if (inside == null and other.index.below(table.root) == null) continue;
            if (inside != null and inside.?.len == 0 and other.cache != null) return .same_cache;
            found = .some;
        }
        return found;
    }

    /// Whether all of `count` shares have their scan cache open, or another
    /// share of the same folder has.
    pub fn allHaveCache(self: *Filestore, count: usize) bool {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        if (self.tables.items.len < count) return false;
        for (self.tables.items) |table| {
            for (self.tables.items) |other| {
                if (other.cache != null and std.mem.eql(u8, other.root, table.root)) break;
            } else return false;
        }
        return true;
    }

    pub const Known = struct { cid: Cid, whole_len: u32 };

    /// What another share has of the file at `path` (its CID, and FileIndex.
    /// wholeLen), if the file is still as it was (file_index.statHash). For
    /// the scanner's thread, the only one that changes files; the lock keeps
    /// the tables.
    pub fn elsewhere(self: *Filestore, table: *const Table, path: []const u8, stat: u64) ?Known {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        for (self.tables.items) |other| {
            if (other == table) continue;
            const inside = other.index.below(path) orelse continue;
            const folder = other.index.folderAt(std.fs.path.dirname(inside) orelse "") orelse continue;
            const id = other.index.findFile(folder, std.fs.path.basename(inside)) orelse continue;
            const file = other.index.files.at(id);
            if (file.stat == stat) return .{ .cid = file.cid, .whole_len = other.index.wholeLen(id) };
        }
        return null;
    }

    /// Adapter for StorageEngine.external.
    pub fn external(self: *Filestore) storage.engine.StorageEngine.External {
        return .{ .ctx = self, .getFn = getErased, .hasFn = hasErased };
    }

    const Located = struct {
        path_buf: [std.fs.max_path_bytes]u8,
        at: FileIndex.Location,
    };

    const Cursor = struct {
        table: usize = 0,
        /// In that table, the place to look at next; null: its first.
        place: ?u32 = null,
        revision: ?u64 = null,
        restarts: u8 = 0,

        /// Each restart follows a change; tried copies are skipped, so this
        /// only bounds a chunk with many stale copies while files change.
        const max_restarts = 64;
    };

    /// The next place that has `cid`; false when there is none left.
    fn locate(self: *Filestore, cid: *const Cid, cursor: *Cursor, attempted: ?*const Attempt.Set, out: *Located) bool {
        while (true) return self.locateSome(cid, cursor, attempted, out) orelse continue;
    }

    /// Null: none among so many looked at, there may be more. The lock is
    /// given up in between.
    fn locateSome(self: *Filestore, cid: *const Cid, cursor: *Cursor, attempted: ?*const Attempt.Set, out: *Located) ?bool {
        var left: u32 = 256;
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        if (cursor.revision != null and cursor.revision.? != self.guard.revision) {
            // An untried copy can now be ahead of the cursor.
            if (cursor.restarts == Cursor.max_restarts) return false;
            cursor.* = .{ .restarts = cursor.restarts + 1 };
        }
        cursor.revision = self.guard.revision;
        while (cursor.table < self.tables.items.len) {
            const index = &self.tables.items[cursor.table].index;
            while (true) {
                const place = cursor.place orelse index.firstPlace(cid);
                if (place == file_index.none) break;
                if (left == 0) return null;
                left -= 1;
                cursor.place = index.nextPlace(place);
                const at = index.locate(place, &out.path_buf) orelse continue; // too long to open
                if (attempted) |tried| if (tried.contains(at)) continue;
                out.at = at;
                return true;
            }
            cursor.place = null;
            cursor.table += 1;
        }
        return false;
    }

    pub const Stats = struct { files: u32, folders: u32, chunks: u32 };

    /// Sizes of `share`'s index, for logs.
    pub fn stats(self: *Filestore, share: []const u8) ?Stats {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        const index = &(self.find(share) orelse return null).index;
        return .{ .files = index.files.live, .folders = index.folders.live, .chunks = index.chunkCount() };
    }

    pub fn has(self: *Filestore, cid: *const Cid) bool {
        self.guard.mutex.lock();
        defer self.guard.mutex.unlock();
        for (self.tables.items) |table| if (table.index.has(cid)) return true;
        return false;
    }

    /// The leaf block (tag byte + data) read back from a shared file.
    /// Try other copies when a file is gone or its bytes no longer match.
    pub fn get(self: *Filestore, cid: *const Cid, allocator: std.mem.Allocator) !?[]u8 {
        return self.getWithReader(cid, allocator, self);
    }

    const Attempt = struct {
        const Set = std.HashMapUnmanaged(FileIndex.Location, void, Context, std.hash_map.default_max_load_percentage);

        const Context = struct {
            pub fn hash(_: Context, key: FileIndex.Location) u64 {
                return std.hash.Wyhash.hash(key.offset ^ key.len, key.path);
            }

            pub fn eql(_: Context, a: FileIndex.Location, b: FileIndex.Location) bool {
                return a.offset == b.offset and a.len == b.len and std.mem.eql(u8, a.path, b.path);
            }
        };
    };

    fn getWithReader(self: *Filestore, cid: *const Cid, allocator: std.mem.Allocator, reader: anytype) !?[]u8 {
        var cursor: Cursor = .{};
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var attempted: Attempt.Set = .empty;

        var found: Located = undefined;
        while (self.locate(cid, &cursor, if (attempted.count() == 0) null else &attempted, &found)) {
            if (try reader.readAt(cid, found.at, allocator)) |block| return block;
            // Out of memory: carry on without recording; restarts stay bounded.
            var tried = found.at;
            tried.path = scratch.dupe(u8, tried.path) catch continue;
            attempted.put(scratch, tried, {}) catch {};
        }
        return null;
    }

    fn readAt(self: *Filestore, cid: *const Cid, at: FileIndex.Location, allocator: std.mem.Allocator) !?[]u8 {
        var file = openRegular(self.io, std.Io.Dir.cwd(), at.path) catch return null;
        defer file.close(self.io);
        const block = try allocator.alloc(u8, 1 + @as(usize, at.len));
        errdefer allocator.free(block);
        block[0] = @intFromEnum(codec.Tag.leaf);
        const n = file.readPositionalAll(self.io, block[1..], at.offset) catch {
            allocator.free(block);
            return null;
        };

        var hash: Cid = undefined;
        std.crypto.hash.sha2.Sha256.hash(block, &hash, .{});
        if (n != at.len or !std.mem.eql(u8, &hash, cid)) {
            allocator.free(block);
            return null; // edited since the scan
        }
        return block;
    }

    fn getErased(ctx: *anyopaque, cid: *const [32]u8, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *Filestore = @ptrCast(@alignCast(ctx));
        return self.get(cid, allocator);
    }

    fn hasErased(ctx: *anyopaque, cid: *const [32]u8) bool {
        const self: *Filestore = @ptrCast(@alignCast(ctx));
        return self.has(cid);
    }
};

/// Do not follow a swapped-in symlink or wait for a FIFO writer.
pub fn openRegular(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File {
    var file: std.Io.File = if (@import("builtin").os.tag == .windows)
        try openChecked(io, dir, path, .read_only)
    else
        .{
            .handle = try std.posix.openat(dir.handle, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0),
            .flags = .{ .nonblocking = true },
        };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return file;
}

/// Opens `path` without following a link: error.SymLinkLoop when it is one.
/// Windows goes through `openChecked`: std's no-follow open there hands out
/// an overlapped handle marked blocking, and a positional read or write on
/// it that has to wait is a crash.
pub fn openNoFollow(io: std.Io, dir: std.Io.Dir, path: []const u8, mode: std.Io.File.OpenMode) !std.Io.File {
    if (@import("builtin").os.tag != .windows) return dir.openFile(io, path, .{ .mode = mode, .follow_symlinks = false });
    return openChecked(io, dir, path, mode);
}

/// Looks at `path` without following it, refuses a link (or any other
/// reparse point), opens it the ordinary way, and refuses again when what
/// was opened is not what was looked at (a link swapped in between).
pub fn openChecked(io: std.Io, dir: std.Io.Dir, path: []const u8, mode: std.Io.File.OpenMode) !std.Io.File {
    const seen = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (seen.kind == .sym_link or seen.kind == .unknown) return error.SymLinkLoop;
    const file = try dir.openFile(io, path, .{ .mode = mode });
    errdefer file.close(io);
    const opened = try file.stat(io);
    if (opened.inode != seen.inode or opened.kind != seen.kind) return error.SymLinkLoop;
    return file;
}

test "openChecked opens a file and refuses a link to one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "bytes" });
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});

    const file = try openChecked(io, tmp.dir, "real.txt", .read_only);
    defer file.close(io);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("bytes", buf[0..try file.readPositionalAll(io, &buf, 0)]);

    try std.testing.expectError(error.SymLinkLoop, openChecked(io, tmp.dir, "link.txt", .read_only));
    try std.testing.expectError(error.SymLinkLoop, openNoFollow(io, tmp.dir, "link.txt", .read_only));
    try std.testing.expectError(error.FileNotFound, openChecked(io, tmp.dir, "missing.txt", .read_only));
}

const testing = std.testing;

fn testCid(index: usize) Cid {
    var cid = [_]u8{0} ** 32;
    std.mem.writeInt(u64, cid[0..8], index, .little);
    return cid;
}

/// One chunk, all of the file.
fn setFile(table: *Table, name: []const u8, cid: Cid, len: u32, seen: u32) !void {
    _ = try table.index.setFile(0, name, 1, &cid, seen, &.{.{ .cid = cid, .offset = 0, .len = len }});
}

fn forgetUnseen(table: *Table, seen: u32) void {
    const Ignore = struct {
        pub fn drop(_: @This(), _: *const FileIndex, _: u32) void {}
    };
    table.index.folders.at(0).stamp = seen;
    table.index.forgetUnseen(seen, Ignore{});
}

fn expectLeaf(store: *Filestore, cid: *const Cid, expected: []const u8) !void {
    const block = (try store.get(cid, testing.allocator)) orelse return error.MissingLeaf;
    defer testing.allocator.free(block);
    try testing.expectEqualSlices(u8, expected, block);
}

test "filestore: a failed replacement keeps the previous file indexed" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store = Filestore.init(allocator, testing.io);
            defer store.deinit();
            const table = try store.prepare("share", "/share/", 1);
            defer store.release(table);
            try testing.expectEqualStrings("/share", table.root);
            const old = testCid(1);
            const shared = testCid(2);
            const fresh = testCid(3);
            _ = try table.index.setFile(0, "file", 1, &testCid(4), 1, &.{
                .{ .cid = old, .offset = 0, .len = 1 },
                .{ .cid = shared, .offset = 1, .len = 1 },
            });
            try setFile(table, "other", shared, 1, 1);
            _ = table.index.setFile(0, "file", 2, &testCid(5), 2, &.{
                .{ .cid = fresh, .offset = 0, .len = 1 },
                .{ .cid = old, .offset = 1, .len = 1 },
                .{ .cid = shared, .offset = 2, .len = 1 },
            }) catch |err| {
                try testing.expect(store.has(&old) and store.has(&shared) and !store.has(&fresh));
                return err;
            };
            try testing.expect(store.has(&fresh));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "filestore: get finds the copy that is left while others go between reads" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c", .data = "chunk" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var store = Filestore.init(allocator, io);
    defer store.deinit();
    const table = try store.prepare("share", base, 1);
    defer store.release(table);
    const cid = storage.block.Block.new("\x00chunk").cid;
    // "a" and "b" are not there any more; "c" is asked last.
    try setFile(table, "a", cid, 5, 1);
    try setFile(table, "c", cid, 5, 2);
    try setFile(table, "b", cid, 5, 1);

    const Reader = struct {
        store: *Filestore,
        table: *Table,
        calls: u8 = 0,

        fn readAt(self: *@This(), key: *const Cid, at: FileIndex.Location, alloc: std.mem.Allocator) !?[]u8 {
            self.calls += 1;
            switch (self.calls) {
                1 => {
                    try testing.expectEqualStrings("a", std.fs.path.basename(at.path));
                    const revision = self.store.guard.revision;
                    try setFile(self.table, "unrelated", testCid(10), 1, 2);
                    try testing.expectEqual(revision, self.store.guard.revision);
                },
                2 => {
                    try testing.expectEqualStrings("b", std.fs.path.basename(at.path));
                    // "c" is now the first, where "a" was.
                    forgetUnseen(self.table, 2);
                },
                else => {},
            }
            return self.store.readAt(key, at, alloc);
        }
    };
    var reader: Reader = .{ .store = &store, .table = table };
    const block = (try store.getWithReader(&cid, allocator, &reader)) orelse return error.MissingLeaf;
    defer allocator.free(block);
    try testing.expectEqualStrings("\x00chunk", block);
    try testing.expectEqual(@as(u8, 3), reader.calls);
}

test "filestore: get skips attempted locations after a share went" {
    const allocator = testing.allocator;
    var store = Filestore.init(allocator, testing.io);
    defer store.deinit();
    const cid = testCid(1);
    for ([_][]const u8{ "x", "y" }) |name| {
        const table = try store.prepare(name, "/", 1);
        defer store.release(table);
        try setFile(table, name, cid, 1, 1);
        try setFile(table, "same", cid, 1, 1);
    }

    const Reader = struct {
        store: *Filestore,
        paths: [4][16]u8 = @splat(@splat(0)),
        calls: u8 = 0,

        fn readAt(self: *@This(), _: *const Cid, at: FileIndex.Location, _: std.mem.Allocator) !?[]u8 {
            @memcpy(self.paths[self.calls][0..at.path.len], at.path);
            self.calls += 1;
            if (self.calls == 2) self.store.detach("x").?.destroy();
            return null;
        }
    };
    var reader: Reader = .{ .store = &store };
    try testing.expectEqual(null, try store.getWithReader(&cid, allocator, &reader));
    // "/same" is the same place in both shares.
    try testing.expectEqual(@as(u8, 3), reader.calls);
    for ([_][]const u8{ "/x", "/same", "/y" }, reader.paths[0..3]) |want, *got| {
        try testing.expectEqualStrings(want, std.mem.sliceTo(got, 0));
    }
}

test "filestore: a copy whose path is too long to open does not hide the others" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ok", .data = "chunk" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var store = Filestore.init(testing.allocator, io);
    defer store.deinit();
    const table = try store.prepare("share", base, 1);
    defer store.release(table);
    const cid = storage.block.Block.new("\x00chunk").cid;
    const leaf = [_]Leaf{.{ .cid = cid, .offset = 0, .len = 5 }};
    var folder: u32 = 0;
    const long: [255]u8 = @splat('d');
    for (0..std.fs.max_path_bytes / 255 + 1) |_| folder = try table.index.addFolder(folder, &long);
    _ = try table.index.setFile(folder, "deep", 1, &cid, 1, &leaf);
    try setFile(table, "ok", cid, 5, 1);
    try expectLeaf(&store, &cid, "\x00chunk");
}

test "filestore: shares with the same chunk both serve it" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var store = Filestore.init(allocator, io);
    defer store.deinit();
    const cid = storage.block.Block.new("\x00chunk").cid;
    const names = [_][]const u8{ "a", "b" };
    for (names) |name| {
        const table = try store.prepare(name, base, 1);
        defer store.release(table);
        try setFile(table, name, cid, 5, 1);
    }
    for (names) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "chunk" });
        try expectLeaf(&store, &cid, "\x00chunk");
        try tmp.dir.deleteFile(io, name);
        try testing.expectEqual(null, try store.get(&cid, allocator));
    }
}

test "filestore: a share removed during a scan is served no more, and freed by the scan" {
    var store = Filestore.init(testing.allocator, testing.io);
    defer store.deinit();
    const table = try store.prepare("share", "/share", 1);
    try setFile(table, "a", testCid(1), 1, 1);
    try testing.expectEqual(null, store.detach("share"));
    try testing.expect(table.gone.load(.acquire) and !store.has(&testCid(1)));
    // Shared anew while the scan of the old one goes on.
    const again = try store.prepare("share", "/share", 2);
    try setFile(table, "b", testCid(2), 1, 1);
    try testing.expect(!store.has(&testCid(2)));
    store.release(table);
    store.release(again);
    store.detach("share").?.destroy();
    try testing.expectEqual(@as(usize, 0), store.tables.items.len);
}
