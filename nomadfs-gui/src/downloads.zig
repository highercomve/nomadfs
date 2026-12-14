//! Downloads: files copied from a device's share or the swarm folder into
//! Downloads/NomadFS. Each copy runs on its own thread and pushes its
//! progress to the page (`download://progress`); the list is kept in
//! `downloads.json` beside the config, so the Downloads view still shows
//! where earlier ones went after a restart.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const nomadfs = @import("nomadfs");
const commands = @import("commands.zig");
const rules = @import("download_rules.zig");

const gpa = std.heap.smp_allocator;
const FileSource = nomadfs.Node.FileSource;
const FolderSource = nomadfs.Node.FolderSource;
const Item = rules.Item;
const Source = union(Item) { file: FileSource, folder: FolderSource };

pub const State = rules.State;

/// The `download://progress` payload: sent every quarter second while a
/// copy runs, and once when it ends.
pub const Progress = struct {
    id: u32,
    rev: u64,
    exists: bool = false,
    done: u64,
    size: u64,
    state: State,
    @"error": []const u8,
    item: Item,
    files_done: u32,
    files_total: u32,
    failed: u32,
};

const events = oriel.App.events(struct { @"download://progress": Progress });

/// Downloads remembered; the oldest finished ones go first.
const max_entries = 200;
/// Folder copies running at once; more would each start a planner and a
/// copy thread (a multi-select can ask for dozens).
pub const max_running_folders = 4;
const emit_interval_ms = 250;

const Download = struct {
    id: u32,
    rev: u64 = 0,
    name: []const u8,
    path: []const u8,
    source: Source,
    size: u64,
    done: u64 = 0,
    files_total: u32 = 0,
    files_done: u32 = 0,
    failed: u32 = 0,
    state: State = .running,
    err: []const u8 = "",
    started: i64,
    finished: i64 = 0,
    /// The opened folder's inode (0 if unknown or rolled back).
    inode: u64 = 0,
    cleanup_failed: bool = false,
    removing: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    last_emit_ms: i64 = 0,

    fn progress(self: Download) Progress {
        return .{
            .id = self.id,
            .rev = self.rev,
            .done = self.done,
            .size = self.size,
            .state = self.state,
            .@"error" = self.err,
            .item = std.meta.activeTag(self.source),
            .files_done = self.files_done,
            .files_total = self.files_total,
            .failed = self.failed,
        };
    }

    fn destroy(self: *Download) void {
        gpa.free(self.name);
        gpa.free(self.path);
        gpa.free(self.err);
        if (self.source == .folder and self.source.folder == .swarm) gpa.free(self.source.folder.swarm);
        gpa.destroy(self);
    }
};

var g_mutex: nomadfs.sync.Mutex = .{};
var g_loaded = false;
var g_next_id: u32 = 1;
var g_list: std.ArrayList(*Download) = .empty;
/// Copies running; cancelAll waits for them.
var g_running: std.atomic.Value(u32) = .init(0);

/// A download as the page sees it.
pub const Info = struct {
    id: u32,
    rev: u64,
    name: []const u8,
    path: []const u8,
    /// The folder it is in.
    folder: []const u8,
    size: u64,
    done: u64,
    state: State,
    @"error": []const u8,
    started: i64,
    finished: i64,
    /// Where it came from, to download it again or stream it: "device"
    /// (`source_id` is the device sharing it) or "swarm" (who added it).
    kind: []const u8,
    source_id: []const u8,
    cid: []const u8,
    /// A swarm folder's path in the swarm ("" otherwise): to download it
    /// again, and to tell two folders with the same name apart.
    dir: []const u8,
    exists: bool,
    item: Item,
    files_total: u32,
    files_done: u32,
    failed: u32,
};

pub const DeviceArgs = struct { peer: []const u8, cid: []const u8, name: []const u8, size: u64 };
pub const SwarmArgs = struct { cid: []const u8, author_id: []const u8, name: []const u8, size: u64 };
pub const DeviceFolderArgs = struct { peer: []const u8, cid: []const u8, name: []const u8 };
pub const SwarmFolderArgs = struct { dir: []const u8, name: []const u8 };
pub const IdArgs = struct { id: u32 };
pub const RemoveArgs = struct { id: u32, delete_file: bool = false };
pub const RangeArgs = struct { id: u32, offset: u64, len: u32 };

/// `invoke("download", { peer, cid, name, size })`: a file a device shares.
pub fn fromDevice(alloc: std.mem.Allocator, args: DeviceArgs) !Info {
    return start(alloc, .{ .share = .{ .peer = .{ .bytes = try commands.parseHex32(args.peer) }, .cid = try commands.parseHex32(args.cid) } }, args.name, args.size);
}

/// `invoke("swarm_download", { cid, author_id, name, size })`.
pub fn fromSwarm(alloc: std.mem.Allocator, args: SwarmArgs) !Info {
    return start(alloc, .{ .swarm = .{ .cid = try commands.parseHex32(args.cid), .author = try commands.parseHex32(args.author_id) } }, args.name, args.size);
}

pub fn folderFromDevice(alloc: std.mem.Allocator, args: DeviceFolderArgs) !Info {
    return startItem(alloc, .{ .folder = .{ .share = .{
        .peer = .{ .bytes = try commands.parseHex32(args.peer) },
        .cid = try commands.parseHex32(args.cid),
    } } }, args.name, 0);
}

pub fn folderFromSwarm(alloc: std.mem.Allocator, args: SwarmFolderArgs) !Info {
    if (args.dir.len == 0) return error.InvalidArgument;
    const dir = try gpa.dupe(u8, args.dir);
    errdefer gpa.free(dir);
    return startItem(alloc, .{ .folder = .{ .swarm = dir } }, args.name, 0);
}

/// `invoke("download_read_range", { id, offset, len })`: base64 bytes of a
/// finished download's saved file, for previews.
pub fn readRange(alloc: std.mem.Allocator, args: RangeArgs) ![]const u8 {
    if (args.len == 0 or args.len > commands.max_range_len) return error.InvalidArgument;
    const buf = try alloc.alloc(u8, args.len);
    defer alloc.free(buf);
    const n = try readSaved(args.id, args.offset, buf);
    return commands.base64Alloc(alloc, buf[0..n]);
}

/// Starts copying `source` into Downloads/NomadFS; returns at once.
pub fn start(alloc: std.mem.Allocator, source: FileSource, name: []const u8, size: u64) !Info {
    return startItem(alloc, .{ .file = source }, name, size);
}

/// Takes ownership of a swarm directory path on success.
fn startItem(alloc: std.mem.Allocator, source: Source, name: []const u8, size: u64) !Info {
    if (!nomadfs.fs.folder_download.validName(name)) return error.InvalidName;
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = try downloadsDir(gpa);
    defer gpa.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);

    g_mutex.lock();
    defer g_mutex.unlock();
    loadLocked();
    if (source == .folder and runningFoldersLocked() >= max_running_folders) return error.TooManyDownloads;
    const d = try gpa.create(Download);
    errdefer gpa.destroy(d);
    const path = try uniquePathLocked(dir, name, std.meta.activeTag(source));
    errdefer gpa.free(path);
    d.* = .{ .id = g_next_id, .name = try gpa.dupe(u8, name), .path = path, .source = source, .size = size, .started = nomadfs.sync.timestamp() };
    errdefer gpa.free(d.name);
    try g_list.append(gpa, d);
    errdefer _ = g_list.pop();
    _ = g_running.fetchAdd(1, .acq_rel);
    errdefer _ = g_running.fetchSub(1, .acq_rel);
    const info = try infoLocked(alloc, d);
    const thread = try std.Thread.spawn(.{}, run, .{d});
    thread.detach();
    g_next_id += 1;
    var invalidated = false;
    for (g_list.items) |entry| {
        if (entry == d or entry.inode == 0) continue;
        const inode = rules.inodeAfterReservation(entry.inode, entry.path, path);
        if (inode == entry.inode) continue;
        entry.inode = inode;
        entry.rev += 1;
        invalidated = true;
    }
    trimLocked();
    if (invalidated) saveLocked();
    return info;
}

const CopyResult = struct {
    bytes: u64,
    files_done: u32 = 0,
    failed: u32 = 0,
    first_error: ?anyerror = null,
};

fn run(d: *Download) void {
    defer _ = g_running.fetchSub(1, .acq_rel);
    // Wait for startItem to finish reserving the path.
    g_mutex.lock();
    g_mutex.unlock();
    const result = copy(d);
    g_mutex.lock();
    d.finished = nomadfs.sync.timestamp();
    if (result) |r| {
        d.done = r.bytes;
        d.files_done = r.files_done;
        d.failed = r.failed;
        d.state = .done;
        if (r.first_error) |err| {
            d.err = rules.partialMessage(gpa, r.failed, describe(err)) catch "";
        }
    } else |err| {
        d.state = if (err == error.Canceled) .canceled else .failed;
        d.err = gpa.dupe(u8, describe(err)) catch "";
        if (d.source == .folder) {
            d.done = 0;
            d.files_done = 0;
            d.inode = rules.inodeAfterRollback(d.inode, d.cleanup_failed);
        }
    }
    d.rev += 1;
    saveLocked();
    var payload = d.progress();
    payload.exists = d.state == .done or (d.source == .folder and d.inode != 0 and savedOutputExists(d));
    // Removal can free the record as soon as this lock is released.
    var err_buf: [512]u8 = undefined;
    payload.@"error" = std.fmt.bufPrint(&err_buf, "{s}", .{payload.@"error"}) catch "";
    g_mutex.unlock();
    events.emit(.@"download://progress", payload);
}

fn copy(d: *Download) !CopyResult {
    // Pinned, not under the command lock: a slow device doesn't stall the
    // app; closing the node cancels the copy first (cancelAll).
    const handle = commands.mediaAcquire() orelse return error.NotRunning;
    defer commands.mediaRelease();
    const node = &handle.node;
    switch (d.source) {
        .file => |source| return .{
            .bytes = try node.saveFile(gpa, source, d.path, d.size, .{ .ctx = d, .on_bytes = onBytes, .cancel = &d.cancel }),
        },
        .folder => |source| {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const plan = try node.planFolderCancelable(arena.allocator(), source, &d.cancel);
            g_mutex.lock();
            d.size = plan.total_bytes;
            d.files_total = @intCast(plan.files.len);
            d.rev += 1;
            const payload = d.progress();
            g_mutex.unlock();
            events.emit(.@"download://progress", payload);
            const result = try node.saveFolder(gpa, plan, d.path, .{ .ctx = d, .on_created = onFolderCreated, .on_cleanup_failed = onFolderCleanupFailed, .on_progress = onFolderProgress, .cancel = &d.cancel });
            defer result.deinit(gpa);
            return .{
                .bytes = result.bytes,
                .files_done = result.files_attempted,
                .failed = result.failed,
                .first_error = result.first_error,
            };
        },
    }
}

fn onFolderCreated(ctx: ?*anyopaque, identity: u64) void {
    const d: *Download = @ptrCast(@alignCast(ctx.?));
    g_mutex.lock();
    defer g_mutex.unlock();
    d.inode = identity;
    d.rev += 1;
    saveLocked();
}

fn onFolderCleanupFailed(ctx: ?*anyopaque) void {
    const d: *Download = @ptrCast(@alignCast(ctx.?));
    g_mutex.lock();
    defer g_mutex.unlock();
    d.cleanup_failed = true;
}

fn onBytes(ctx: ?*anyopaque, done: u64) void {
    const d: *Download = @ptrCast(@alignCast(ctx.?));
    g_mutex.lock();
    d.done = done;
    emitProgressLocked(d);
}

fn onFolderProgress(ctx: ?*anyopaque, files_done: u32, done: u64) void {
    const d: *Download = @ptrCast(@alignCast(ctx.?));
    g_mutex.lock();
    d.done = done;
    d.files_done = files_done;
    emitProgressLocked(d);
}

/// Releases the progress lock before emitting to the page.
fn emitProgressLocked(d: *Download) void {
    d.rev += 1;
    const now = nomadfs.sync.monotonicMillis();
    if (now - d.last_emit_ms < emit_interval_ms) {
        g_mutex.unlock();
        return;
    }
    d.last_emit_ms = now;
    const payload = d.progress();
    g_mutex.unlock();
    events.emit(.@"download://progress", payload);
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.Canceled => "Canceled",
        error.NotRunning => "NomadFS isn't running",
        error.AllAddressesFailed, error.HoldersUnreachable, error.PeerUnreachable => "The device that has it is offline",
        error.BlockNotFound => "None of the devices asked has it",
        error.NoHolderAskable => "Its devices said no a moment ago; try again in a minute",
        error.NoHolders => "No device is known to keep it",
        error.NoSpaceLeft => "The disk is full",
        error.AccessDenied, error.PermissionDenied => "No permission to write to the Downloads folder",
        error.FileTooLarge => "The file is larger than its listing said",
        error.FileIncomplete => "The file is shorter than its listing said",
        error.FolderTooLarge => "The folder has too many files to download at once",
        error.FolderTooDeep => "The folder has too many folders inside each other",
        error.InvalidName => "Its name can't be used for a file",
        error.UnsupportedName => "Its name can't be used on this system",
        error.PathAlreadyExists => "Too many downloads with that name already",
        error.NotDir, error.NotADirectory => "It isn't a folder anymore",
        error.TooManyDownloads => "Wait for a running download to finish",
        error.Changed => "It changed since it was downloaded, so it was only taken off the list",
        else => @errorName(err),
    };
}

/// Stops every copy and waits for them (the node is about to close).
pub fn cancelAll() void {
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        for (g_list.items) |d| if (d.state == .running) d.cancel.store(true, .release);
    }
    while (g_running.load(.acquire) > 0) nomadfs.sync.sleep(10 * std.time.ns_per_ms);
}

/// Every download, newest first.
pub fn list(alloc: std.mem.Allocator) ![]Info {
    g_mutex.lock();
    defer g_mutex.unlock();
    loadLocked();
    const out = try alloc.alloc(Info, g_list.items.len);
    for (out, 0..) |*o, i| o.* = try infoLocked(alloc, g_list.items[g_list.items.len - 1 - i]);
    return out;
}

/// Stops a running copy (its partial file is deleted).
pub fn cancel(id: u32) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const d = findLocked(id) orelse return error.NotFound;
    d.cancel.store(true, .release);
}

/// Takes a finished download off the list, optionally deleting its output.
pub fn remove(id: u32, delete_file: bool) !void {
    const d, const action = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        const d = findLocked(id) orelse return error.NotFound;
        const action = try rules.removeAction(
            d.state,
            std.meta.activeTag(d.source),
            d.removing,
            delete_file,
            delete_file and pathInUseLocked(d.path, d),
        );
        // Pin the record and reserve its path until the disk operation ends.
        d.removing = true;
        break :blk .{ d, action };
    };
    const result = switch (action) {
        .forget => {},
        .changed => error.Changed,
        .delete => deleteSaved(d),
    };

    g_mutex.lock();
    defer g_mutex.unlock();
    if (rules.forgetAfterDelete(result)) {
        for (g_list.items, 0..) |entry, i| {
            if (entry != d) continue;
            _ = g_list.orderedRemove(i);
            d.destroy();
            saveLocked();
            break;
        }
    } else {
        d.removing = false;
    }
    return result catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Runs without g_mutex: remove() pinned `d` (terminal state, `removing`
/// set), and nothing changes or frees a pinned record until remove() ends.
fn deleteSaved(d: *const Download) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    switch (d.source) {
        .folder => {
            const st = try cwd.statFile(io, d.path, .{ .follow_symlinks = false });
            if (!rules.sameFolder(d.inode, st.kind, st.inode)) return error.Changed;
            try cwd.deleteTree(io, d.path);
        },
        .file => try cwd.deleteFile(io, d.path),
    }
}

fn pathInUseLocked(path: []const u8, except: ?*const Download) bool {
    for (g_list.items) |d| {
        if (d != except and (d.state == .running or d.removing) and std.mem.eql(u8, d.path, path)) return true;
    }
    return false;
}

fn runningFoldersLocked() u32 {
    var n: u32 = 0;
    for (g_list.items) |d| {
        if (d.state == .running and d.source == .folder) n += 1;
    }
    return n;
}

pub const OpenArgs = struct { id: u32, mime: []const u8 };

/// `invoke("download_open", { id, mime })`: the saved file in another app
/// (the chooser on Android, the default app for `mime` on the desktop).
pub fn open(args: OpenArgs) !void {
    if (!validMime(args.mime)) return error.InvalidArgument;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try savedPathZ(args.id, .file, &path_buf);
    var mime_buf: [128]u8 = undefined;
    oriel.App.openPath(path, try std.fmt.bufPrintZ(&mime_buf, "{s}", .{args.mime}));
}

/// `invoke("downloads_open_folder")`: the downloads folder in the file
/// manager (Files on Android).
pub fn openFolder() !void {
    const dir = try folder(gpa);
    defer gpa.free(dir);
    const dir_z = try gpa.dupeZ(u8, dir);
    defer gpa.free(dir_z);
    oriel.App.openPath(dir_z, "inode/directory");
}

/// Opens a finished folder download in the file manager.
pub fn openDownloadFolder(id: u32) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try savedPathZ(id, .folder, &path_buf);
    oriel.App.openPath(path, "inode/directory");
}

/// A finished download's path, NUL-terminated in `buf`.
fn savedPathZ(id: u32, item: Item, buf: *[std.fs.max_path_bytes]u8) ![:0]const u8 {
    g_mutex.lock();
    defer g_mutex.unlock();
    loadLocked();
    const d = findLocked(id) orelse return error.NotFound;
    if (std.meta.activeTag(d.source) != item) return if (item == .file) error.IsDir else error.NotDir;
    if (d.state != .done) return error.FileNotFound;
    // A folder opens only while it is still the one downloaded, not
    // something that took its name later.
    if (item == .folder) {
        const io = std.Io.Threaded.global_single_threaded.io();
        const st = try std.Io.Dir.cwd().statFile(io, d.path, .{ .follow_symlinks = false });
        if (!rules.sameFolder(d.inode, st.kind, st.inode)) return error.Changed;
    }
    return std.fmt.bufPrintZ(buf, "{s}", .{d.path}) catch error.NameTooLong;
}

/// `type/subtype` from [a-z0-9.+-].
fn validMime(m: []const u8) bool {
    if (m.len == 0 or m.len > 100) return false;
    var slashes: usize = 0;
    for (m) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '+', '-' => {},
        '/' => slashes += 1,
        else => return false,
    };
    return slashes == 1 and m[0] != '/' and m[m.len - 1] != '/';
}

/// Takes every finished download off the list (the files stay).
pub fn clearFinished() void {
    g_mutex.lock();
    defer g_mutex.unlock();
    var i: usize = 0;
    while (i < g_list.items.len) {
        const d = g_list.items[i];
        if (d.state == .running or d.removing) {
            i += 1;
            continue;
        }
        _ = g_list.orderedRemove(i);
        d.destroy();
    }
    saveLocked();
}

/// Reads a finished download's saved file: previews and the media server
/// play it from the disk instead of the network.
pub fn readSaved(id: u32, offset: u64, dest: []u8) !usize {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        loadLocked();
        const d = findLocked(id) orelse return error.FileNotFound;
        if (d.source == .folder) return error.IsDir;
        if (d.state != .done or d.path.len > path_buf.len) return error.FileNotFound;
        @memcpy(path_buf[0..d.path.len], d.path);
        break :blk path_buf[0..d.path.len];
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return file.readPositionalAll(io, dest, offset);
}

fn findLocked(id: u32) ?*Download {
    for (g_list.items) |d| if (d.id == id) return d;
    return null;
}

fn savedOutputExists(d: *const Download) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const item = std.meta.activeTag(d.source);
    return if (std.Io.Dir.cwd().statFile(io, d.path, .{ .follow_symlinks = false })) |st|
        switch (item) {
            .file => st.kind == .file,
            .folder => if (d.state == .failed or d.state == .canceled)
                rules.sameFolder(d.inode, st.kind, st.inode)
            else
                st.kind == .directory,
        }
    else |_|
        false;
}

fn infoLocked(alloc: std.mem.Allocator, d: *const Download) !Info {
    const src = try sourceInfo(alloc, d.source);
    return .{
        .id = d.id,
        .rev = d.rev,
        .name = try alloc.dupe(u8, d.name),
        .path = try alloc.dupe(u8, d.path),
        .folder = try alloc.dupe(u8, std.fs.path.dirname(d.path) orelse ""),
        .size = d.size,
        .done = d.done,
        .state = d.state,
        .@"error" = try alloc.dupe(u8, d.err),
        .started = d.started,
        .finished = d.finished,
        .kind = src.kind,
        .source_id = src.source_id,
        .cid = src.cid,
        .dir = try alloc.dupe(u8, src.dir),
        .exists = savedOutputExists(d),
        .item = std.meta.activeTag(d.source),
        .files_total = d.files_total,
        .files_done = d.files_done,
        .failed = d.failed,
    };
}

fn sourceInfo(alloc: std.mem.Allocator, source: Source) !struct {
    kind: []const u8,
    source_id: []const u8,
    cid: []const u8,
    dir: []const u8 = "",
} {
    const kind: []const u8, const source_id: [32]u8, const cid: [32]u8 = switch (source) {
        .file => |file| switch (file) {
            .share => |src| .{ "device", src.peer.bytes, src.cid },
            .swarm => |src| .{ "swarm", src.author, src.cid },
        },
        .folder => |folder_source| switch (folder_source) {
            .share => |src| .{ "device", src.peer.bytes, src.cid },
            .swarm => |dir| return .{ .kind = "swarm", .source_id = "", .cid = "", .dir = dir },
        },
    };
    return .{
        .kind = kind,
        .source_id = try commands.hexAlloc(alloc, &source_id),
        .cid = try commands.hexAlloc(alloc, &cid),
    };
}

/// Forgets the oldest finished downloads past max_entries.
fn trimLocked() void {
    var i: usize = 0;
    while (g_list.items.len > max_entries and i < g_list.items.len) {
        const d = g_list.items[i];
        if (d.state == .running or d.removing) {
            i += 1;
            continue;
        }
        _ = g_list.orderedRemove(i);
        d.destroy();
    }
}

/// Downloads/NomadFS: the shared Download folder on Android (readable by
/// other apps; needs all-files access), $HOME/Downloads elsewhere.
fn downloadsDir(alloc: std.mem.Allocator) ![]const u8 {
    if (builtin.abi.isAndroid()) return alloc.dupe(u8, "/storage/emulated/0/Download/NomadFS");
    const home_env = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = nomadfs.env.getEnv(alloc, home_env) orelse return error.HomeNotFound;
    defer alloc.free(home);
    return std.fs.path.join(alloc, &.{ home, "Downloads", "NomadFS" });
}

/// The downloads folder, created if missing (the page opens it).
pub fn folder(alloc: std.mem.Allocator) ![]const u8 {
    const dir = try downloadsDir(alloc);
    errdefer alloc.free(dir);
    std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), dir) catch {};
    return dir;
}

/// `dir/name`, or `dir/name (n).ext` when a file or a running download
/// has that name already.
fn uniquePathLocked(dir: []const u8, name: []const u8, item: Item) ![]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const ext = if (item == .file) std.fs.path.extension(name) else "";
    const stem = name[0 .. name.len - ext.len];
    var n: u32 = 0;
    while (n < 1000) : (n += 1) {
        const candidate = if (n == 0)
            try std.fs.path.join(gpa, &.{ dir, name })
        else
            try std.fmt.allocPrint(gpa, "{s}/{s} ({d}){s}", .{ dir, stem, n, ext });
        if (!pathInUseLocked(candidate, null)) {
            _ = std.Io.Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return candidate,
                else => {
                    gpa.free(candidate);
                    return err;
                },
            };
        }
        gpa.free(candidate);
    }
    return error.PathAlreadyExists;
}

// ---- downloads.json ----

/// One line of downloads.json; CIDs and device IDs as hex.
const Saved = struct {
    id: u32,
    name: []const u8,
    path: []const u8,
    kind: []const u8,
    source_id: []const u8,
    cid: []const u8,
    size: u64,
    done: u64,
    state: State,
    @"error": []const u8 = "",
    started: i64,
    finished: i64,
    item: Item = .file,
    files_total: u32 = 0,
    files_done: u32 = 0,
    failed: u32 = 0,
    dir: []const u8 = "",
    inode: u64 = 0,
    identity_version: u32 = 0,
};

fn jsonPath(alloc: std.mem.Allocator) ![]const u8 {
    const dir = try commands.dataDir(alloc);
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, "downloads.json" });
}

/// Reads downloads.json once. A copy the app was running when it stopped
/// is marked failed, and its partial file deleted.
fn loadLocked() void {
    if (g_loaded) return;
    g_loaded = true;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = jsonPath(gpa) catch return;
    defer gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 << 20)) catch return;
    defer gpa.free(bytes);
    const parsed = std.json.parseFromSlice([]Saved, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var interrupted = false;
    for (parsed.value) |s| {
        const d = fromSaved(s) catch continue;
        if (d.state == .running) {
            if (d.source == .file) std.Io.Dir.cwd().deleteFile(io, d.path) catch {};
            d.state = .failed;
            gpa.free(d.err);
            d.err = gpa.dupe(u8, rules.interrupted_message) catch "";
            interrupted = true;
        }
        g_list.append(gpa, d) catch {
            d.destroy();
            break;
        };
        g_next_id = @max(g_next_id, d.id +% 1);
    }
    if (interrupted) saveLocked();
}

fn fromSaved(s: Saved) !*Download {
    const is_swarm = std.mem.eql(u8, s.kind, "swarm");
    const source: Source = if (is_swarm and s.item == .folder) blk: {
        break :blk .{ .folder = .{ .swarm = try gpa.dupe(u8, s.dir) } };
    } else blk: {
        const source_id = try commands.parseHex32(s.source_id);
        const cid = try commands.parseHex32(s.cid);
        if (is_swarm) break :blk .{ .file = .{ .swarm = .{ .author = source_id, .cid = cid } } };
        const peer: nomadfs.net.id.NodeID = .{ .bytes = source_id };
        break :blk switch (s.item) {
            .file => .{ .file = .{ .share = .{ .peer = peer, .cid = cid } } },
            .folder => .{ .folder = .{ .share = .{ .peer = peer, .cid = cid } } },
        };
    };
    errdefer if (source == .folder and source.folder == .swarm) gpa.free(source.folder.swarm);
    const d = try gpa.create(Download);
    errdefer gpa.destroy(d);
    const name = try gpa.dupe(u8, s.name);
    errdefer gpa.free(name);
    const path = try gpa.dupe(u8, s.path);
    errdefer gpa.free(path);
    d.* = .{ .id = s.id, .name = name, .path = path, .source = source, .size = s.size, .state = s.state, .err = try gpa.dupe(u8, s.@"error"), .started = s.started, .finished = s.finished };
    d.done = s.done;
    d.files_total = s.files_total;
    d.files_done = s.files_done;
    d.failed = s.failed;
    d.inode = rules.restoredInode(s.identity_version, s.inode);
    return d;
}

/// Writes downloads.json (temp file, then rename); a failure only loses
/// the list, never a download.
fn saveLocked() void {
    saveFallible() catch |err| std.log.warn("downloads: can't save the list: {s}", .{@errorName(err)});
}

fn saveFallible() !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try arena.alloc(Saved, g_list.items.len);
    for (g_list.items, out) |d, *o| {
        const src = try sourceInfo(arena, d.source);
        o.* = .{
            .id = d.id,
            .name = d.name,
            .path = d.path,
            .kind = src.kind,
            .source_id = src.source_id,
            .cid = src.cid,
            .size = d.size,
            .done = d.done,
            .state = d.state,
            .@"error" = d.err,
            .started = d.started,
            .finished = d.finished,
            .item = std.meta.activeTag(d.source),
            .files_total = d.files_total,
            .files_done = d.files_done,
            .failed = d.failed,
            .dir = src.dir,
            .inode = d.inode,
            .identity_version = if (d.inode == 0) 0 else rules.handle_identity_version,
            };
    }
    const bytes = try std.json.Stringify.valueAlloc(arena, out, .{});
    const path = try jsonPath(arena);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true });
        defer file.close(io);
        try file.writePositionalAll(io, bytes, 0);
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io);
}
