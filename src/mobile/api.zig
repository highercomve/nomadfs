//! C ABI surface for mobile bindings and other FFI clients.
//!
//! Rules of the surface:
//! - every export returns a `c_int` status (0 = ok) or a nullable handle /
//!   string; Zig panics never cross the boundary;
//! - strings are NUL-terminated, UTF-8-safe bytes owned by the caller on the
//!   way in (freewheeling with `nomadfs_free` on the way out);
//! - the handle returned by `nomadfs_node_new` must be released exactly once
//!   with `nomadfs_node_free`; `nomadfs_free` releases returned strings;
//! - calls on one handle are thread-safe. Folder transfers can run alongside
//!   other calls and can be canceled from another thread;
//! - `nomadfs_node_free` waits for calls already in progress; callers must
//!   not reuse a freed handle (its address may be reused by a new node);
//! - config paths, file paths and CID strings follow the CLI semantics.

const std = @import("std");
const nomadfs = @import("../root.zig");
const sync = nomadfs.sync;

pub const version_string = "0.1.0";

/// Status codes. Documented in the header this module shapes; unknown
/// failures collapse to `internal_error`.
pub const nomadfs_ok: c_int = 0;
const invalid_argument: c_int = 1;
const storage_disabled: c_int = 2;
const unavailable: c_int = 3;
const file_too_large: c_int = 4;
const not_found: c_int = 5;
const canceled: c_int = 6;
const already_exists: c_int = 7;
const folder_too_large: c_int = 8;
const internal_error: c_int = 9;
const no_space: c_int = 10;
const permission_denied: c_int = 11;
const invalid_data: c_int = 12;
const out_of_memory: c_int = 13;
const max_file_bytes: u64 = 4 * 1024 * 1024 * 1024;

fn mapError(err: anyerror) c_int {
    return switch (err) {
        error.StorageDisabled => storage_disabled,
        error.FileTooLarge => file_too_large,
        error.FolderTooLarge, error.FolderTooDeep => folder_too_large,
        error.Canceled => canceled,
        error.PathAlreadyExists => already_exists,
        error.NotADirectory => invalid_argument,
        error.InvalidName, error.UnsupportedName, error.InvalidManifest => invalid_data,
        error.NoSpaceLeft, error.DiskQuota => no_space,
        error.AccessDenied, error.PermissionDenied => permission_denied,
        error.NotSynced,
        error.NoProvider,
        error.ProviderUnreachable,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        // A holder that didn't answer the dial in time (cluster's
        // connectBlockPeer): the network, not this node, failed.
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.NoBlockFound,
        error.QuorumNotReached,
        error.StoreFailed,
        error.NoHolders,
        error.NoHolderAskable,
        error.HoldersUnreachable,
        error.PeerUnreachable,
        error.AllAddressesFailed,
        => unavailable,
        error.FileNotFound,
        error.BlockNotFound,
        => not_found,
        else => internal_error,
    };
}

const allocator = nomadfs.heap.gpa;

/// Wraps a Node so FFI callers cannot misuse it: one mutex per handle,
/// explicit lifetime, and no Zig API types in exported signatures.
pub const NodeHandle = struct {
    mutex: sync.Mutex = .{},
    node: nomadfs.Node,
    config: nomadfs.config.Config,
    /// The config file (owned): settings changed through the API are saved
    /// there too (settings.zig).
    config_path: []u8,
    /// Owned copies of the bootstrap URLs the running bootstrap thread may
    /// still be reading. Freed after `node.deinit()` joins that thread.
    urls: []const []const u8 = &.{},
    running: *std.atomic.Value(bool),
    started: bool = false,
    stopped: bool = false,
    folders_mutex: sync.Mutex = .{},
    folders: std.DoublyLinkedList = .{},
    folders_closed: bool = false,
    refs: usize = 0,
    next: ?*NodeHandle = null,
};

// Registry lookup pins a handle before touching its mutex. Free removes it
// first, preventing new pins, then waits for both active and queued calls.
var handles_mutex: sync.Mutex = .{};
var handles_cond: sync.Condition = .{};
var handles: ?*NodeHandle = null;

fn registerHandle(self: *NodeHandle) void {
    handles_mutex.lock();
    defer handles_mutex.unlock();
    self.next = handles;
    handles = self;
}

fn acquireHandle(node: ?*NodeHandle) ?*NodeHandle {
    const requested = node orelse return null;
    handles_mutex.lock();
    defer handles_mutex.unlock();
    var current = handles;
    while (current) |self| : (current = self.next) {
        if (self == requested) {
            self.refs += 1;
            return self;
        }
    }
    return null;
}

fn releaseHandle(self: *NodeHandle) void {
    handles_mutex.lock();
    defer handles_mutex.unlock();
    std.debug.assert(self.refs > 0);
    self.refs -= 1;
    if (self.refs == 0) handles_cond.broadcast();
}

fn retireHandle(node: ?*NodeHandle) ?*NodeHandle {
    const requested = node orelse return null;
    handles_mutex.lock();
    defer handles_mutex.unlock();
    var link = &handles;
    while (link.*) |self| : (link = &self.next) {
        if (self != requested) continue;
        link.* = self.next;
        cancelFolderCalls(self, true);
        while (self.refs != 0) handles_cond.wait(&handles_mutex);
        return self;
    }
    return null;
}

fn spanSlice(p: ?[*:0]const u8) ?[]const u8 {
    if (p) |ptr| return std.mem.span(ptr);
    return null;
}

const version: [*:0]const u8 = version_string;

pub export fn nomadfs_version() [*:0]const u8 {
    return version;
}

fn nodeNewInternal(config_value: nomadfs.config.Config, config_path: []const u8) !*NodeHandle {
    var config = config_value;
    errdefer config.deinit(allocator);
    const path = try allocator.dupe(u8, config_path);
    errdefer allocator.free(path);
    var node = try nomadfs.Node.init(allocator, config);
    errdefer node.deinit();
    const running = try allocator.create(std.atomic.Value(bool));
    errdefer allocator.destroy(running);
    running.* = std.atomic.Value(bool).init(false);
    const self = try allocator.create(NodeHandle);
    self.* = .{ .node = node, .config = config, .config_path = path, .running = running };
    self.node.rememberConfig(path) catch {};
    registerHandle(self);
    return self;
}

pub export fn nomadfs_node_new(config_path: ?[*:0]const u8) ?*NodeHandle {
    const path = spanSlice(config_path) orelse return null;
    const config = nomadfs.config.parseConfig(allocator, path) catch return null;
    return nodeNewInternal(config, path) catch null;
}

pub export fn nomadfs_node_free(node: ?*NodeHandle) void {
    const self = retireHandle(node) orelse return;
    self.running.store(false, .release);
    self.node.deinit();
    self.config.deinit(allocator);
    allocator.free(self.config_path);
    for (self.urls) |url| allocator.free(url);
    if (self.urls.len > 0) allocator.free(self.urls);
    allocator.destroy(self.running);
    allocator.destroy(self);
}

/// Binds the listener before reporting success; the manager owns its threads.
pub export fn nomadfs_node_run(node: ?*NodeHandle) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.stopped) return unavailable;
    if (self.started) return if (self.running.load(.acquire)) nomadfs_ok else unavailable;

    self.running.store(true, .release);
    self.node.listen(self.running, self.config) catch {
        self.running.store(false, .release);
        self.node.stopListener();
        self.stopped = true;
        return unavailable;
    };
    self.started = true;
    return nomadfs_ok;
}

/// Connects to a comma-separated list of bootstrap peers in the background.
pub export fn nomadfs_node_bootstrap(node: ?*NodeHandle, urls_csv: ?[*:0]const u8) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    const csv = spanSlice(urls_csv) orelse return invalid_argument;

    self.mutex.lock();
    defer self.mutex.unlock();

    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |piece| {
        if (piece.len == 0) continue;
        const dup = allocator.dupe(u8, piece) catch {
            freeUrlList(&list);
            return internal_error;
        };
        list.append(allocator, dup) catch {
            allocator.free(dup);
            freeUrlList(&list);
            return internal_error;
        };
    }

    // Own the slice BEFORE spawning: the bootstrap thread reads it at its
    // own pace, so it must not point at a buffer we might still resize.
    const owned = list.toOwnedSlice(allocator) catch {
        freeUrlList(&list);
        return internal_error;
    };
    // The previous thread joined first inside bootstrap(), so the urls it
    // reads are safe to release afterwards.
    self.node.bootstrap(owned, self.config.node.swarm_key) catch {
        freeUrls(owned);
        return internal_error;
    };
    for (self.urls) |url| allocator.free(url);
    if (self.urls.len > 0) allocator.free(self.urls);
    self.urls = owned;
    return nomadfs_ok;
}

/// Frees a url list owned by nothing else; used on failure paths.
fn freeUrlList(list: *std.ArrayList([]const u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

fn freeUrls(urls: []const []const u8) void {
    for (urls) |url| allocator.free(url);
    if (urls.len > 0) allocator.free(urls);
}

pub export fn nomadfs_node_stop(node: ?*NodeHandle) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    cancelFolderCalls(self, true);
    self.running.store(false, .release);
    self.node.stopListener();
    self.stopped = true;
    return nomadfs_ok;
}

/// Reads `in_path`, chunks it into the local DAG and returns the root CID
/// as a hex string (callers free it with `nomadfs_free`). The write fails
/// (NULL) when the provider record cannot reach the write quorum, which is
/// also what happens while offline; the blocks are kept locally either way
/// and a retry after connecting announces them.
pub export fn nomadfs_put_file(node: ?*NodeHandle, in_path: ?[*:0]const u8) ?[*:0]u8 {
    const self = acquireHandle(node) orelse return null;
    defer releaseHandle(self);
    const path = spanSlice(in_path) orelse return null;

    self.mutex.lock();
    defer self.mutex.unlock();

    const io = std.Io.Threaded.global_single_threaded.io();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);

    var reader = FileReader{ .io = io, .file = file };
    const root = self.node.block_manager.put(&reader) catch return null;
    defer allocator.free(root);
    return hexCid(root[0..32].*) catch null;
}

/// Writes the file rooted at the hex CID to `out_path`. Creates or
/// truncates the output file.
pub export fn nomadfs_get_file(node: ?*NodeHandle, cid: ?[*:0]const u8, out_path: ?[*:0]const u8) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    const cid_text = spanSlice(cid) orelse return invalid_argument;
    const path = spanSlice(out_path) orelse return invalid_argument;

    self.mutex.lock();
    defer self.mutex.unlock();

    const root = parseCid(cid_text) catch return invalid_argument;

    const io = std.Io.Threaded.global_single_threaded.io();
    var file = std.Io.Dir.cwd().createFile(io, path, .{}) catch return internal_error;
    defer file.close(io);

    var writer = FileWriter{ .io = io, .file = file };
    _ = self.node.block_manager.get(&root, &writer, .{ .max_bytes = max_file_bytes }) catch |err| {
        std.debug.print("get failed: {any}\n", .{err});
        _ = std.Io.Dir.cwd().deleteFile(io, path) catch {};
        return mapError(err);
    };
    return nomadfs_ok;
}

const NomadCancel = std.atomic.Value(bool);

pub export fn nomadfs_cancel_new() ?*NomadCancel {
    const token = allocator.create(NomadCancel) catch return null;
    token.* = .init(false);
    return token;
}

pub export fn nomadfs_cancel_set(token: ?*NomadCancel) void {
    if (token) |flag| flag.store(true, .release);
}

pub export fn nomadfs_cancel_free(token: ?*NomadCancel) void {
    if (token) |flag| allocator.destroy(flag);
}

const FolderProgressFn = *const fn (?*anyopaque, u32, u32, u64, u64) callconv(.c) void;

const FolderCall = struct {
    link: std.DoublyLinkedList.Node = .{},
    cancel: *NomadCancel,
    progress: ?FolderProgressFn,
    ctx: ?*anyopaque,
    files_total: u32 = 0,
    bytes_total: u64 = 0,
    cleanup_failed: bool = false,

    fn created(ctx: ?*anyopaque, _: u64) void {
        report(ctx, 0, 0);
    }

    fn report(ctx: ?*anyopaque, files_done: u32, bytes_done: u64) void {
        const self: *FolderCall = @ptrCast(@alignCast(ctx.?));
        if (self.progress) |callback| callback(self.ctx, files_done, self.files_total, bytes_done, self.bytes_total);
    }

    fn cleanupFailed(ctx: ?*anyopaque) void {
        const self: *FolderCall = @ptrCast(@alignCast(ctx.?));
        self.cleanup_failed = true;
    }
};

pub export fn nomadfs_get_swarm_folder(node: ?*NodeHandle, dir: ?[*:0]const u8, out_dir: ?[*:0]const u8, token: ?*NomadCancel, progress: ?FolderProgressFn, ctx: ?*anyopaque, out_summary_json: ?*?[*:0]u8) c_int {
    const summary = out_summary_json orelse return invalid_argument;
    summary.* = null;
    if (token) |flag| if (flag.load(.acquire)) return canceled;
    const source = spanSlice(dir) orelse return invalid_argument;
    return getFolder(node, .{ .swarm = source }, out_dir, token, progress, ctx, summary);
}

pub export fn nomadfs_get_share_folder(node: ?*NodeHandle, peer_hex: ?[*:0]const u8, dir_cid_hex: ?[*:0]const u8, out_dir: ?[*:0]const u8, token: ?*NomadCancel, progress: ?FolderProgressFn, ctx: ?*anyopaque, out_summary_json: ?*?[*:0]u8) c_int {
    const summary = out_summary_json orelse return invalid_argument;
    summary.* = null;
    if (token) |flag| if (flag.load(.acquire)) return canceled;
    const peer = parseCid(spanSlice(peer_hex) orelse return invalid_argument) catch return invalid_argument;
    const cid = parseCid(spanSlice(dir_cid_hex) orelse return invalid_argument) catch return invalid_argument;
    return getFolder(node, .{ .share = .{ .peer = .{ .bytes = peer }, .cid = cid } }, out_dir, token, progress, ctx, summary);
}

pub export fn nomadfs_cancel_folders(node: ?*NodeHandle) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    cancelFolderCalls(self, false);
    return nomadfs_ok;
}

fn cancelFolderCalls(self: *NodeHandle, close: bool) void {
    self.folders_mutex.lock();
    defer self.folders_mutex.unlock();
    if (close) self.folders_closed = true;
    var link = self.folders.first;
    while (link) |entry| : (link = entry.next) {
        const call: *FolderCall = @fieldParentPtr("link", entry);
        call.cancel.store(true, .release);
    }
}

fn getFolder(node: ?*NodeHandle, source: nomadfs.Node.FolderSource, out_dir: ?[*:0]const u8, token: ?*NomadCancel, progress: ?FolderProgressFn, ctx: ?*anyopaque, summary: *?[*:0]u8) c_int {
    const dest = spanSlice(out_dir) orelse return invalid_argument;
    if (!nomadfs.fs.folder_download.validName(std.fs.path.basename(dest))) return invalid_argument;
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);

    // The registry pin protects the node lifetime. Folder services synchronize
    // their own state. Use a separate lock only to register the cancel flag.
    var local_cancel: NomadCancel = .init(false);
    var call: FolderCall = .{ .cancel = token orelse &local_cancel, .progress = progress, .ctx = ctx };
    self.folders_mutex.lock();
    if (self.folders_closed) {
        self.folders_mutex.unlock();
        return canceled;
    }
    self.folders.append(&call.link);
    self.folders_mutex.unlock();
    defer {
        self.folders_mutex.lock();
        self.folders.remove(&call.link);
        self.folders_mutex.unlock();
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const result = copyFolder(&self.node, scratch, source, dest, &call) catch |err| {
        summary.* = folderSummary(scratch, .{ .first_error = err }, call.cleanup_failed) catch null;
        return mapError(err);
    };
    defer result.deinit(allocator);
    summary.* = folderSummary(scratch, result, call.cleanup_failed) catch return out_of_memory;
    return nomadfs_ok;
}

fn copyFolder(node: *nomadfs.Node, scratch: std.mem.Allocator, source: nomadfs.Node.FolderSource, dest: []const u8, call: *FolderCall) !nomadfs.Node.FolderResult {
    const plan = try node.planFolderCancelable(scratch, source, call.cancel);
    call.files_total = @intCast(plan.files.len);
    call.bytes_total = plan.total_bytes;
    return node.saveFolder(allocator, plan, dest, .{
        .ctx = call,
        .on_created = if (call.progress != null) FolderCall.created else null,
        .on_progress = if (call.progress != null) FolderCall.report else null,
        .on_cleanup_failed = FolderCall.cleanupFailed,
        .cancel = call.cancel,
    });
}

fn folderSummary(scratch: std.mem.Allocator, result: nomadfs.Node.FolderResult, cleanup_failed: bool) ![:0]u8 {
    const paths = try scratch.alloc([]const u8, result.failed_paths.len);
    for (result.failed_paths, paths) |path, *out| {
        // The filesystem can carry non-UTF-8 names. Keep JSON paths strings.
        out.* = path;
        if (!std.unicode.utf8ValidateSlice(path)) out.* = try escapedFolderPath(scratch, path);
    }
    const json = try std.json.Stringify.valueAlloc(scratch, .{
        .files = result.files_saved,
        .bytes = result.bytes,
        .failed = result.failed,
        .failed_paths = paths,
        .first_error = if (result.first_error) |err| @errorName(err) else null,
        .cleanup_failed = cleanup_failed,
    }, .{});
    return allocator.dupeZ(u8, json);
}

fn escapedFolderPath(scratch: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    for (path) |byte| {
        if (std.ascii.isAscii(byte)) {
            try out.writer.writeByte(byte);
        } else {
            try out.writer.print("\\x{x:0>2}", .{byte});
        }
    }
    return out.written();
}

/// Writes the node's own device ID as a 64 hex-character string into `out`
/// (`out` must hold at least 65 bytes).
pub export fn nomadfs_node_device_id(node: ?*NodeHandle, out: ?[*]u8, out_len: usize) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    const buf = out orelse return invalid_argument;
    if (out_len < 65) return invalid_argument;

    self.mutex.lock();
    defer self.mutex.unlock();
    const hex = std.fmt.bytesToHex(self.node.device_identity.deviceId().bytes, .lower);
    @memcpy(buf[0..64], &hex);
    buf[64] = 0;
    return nomadfs_ok;
}

/// The read cache: bytes and blocks held, and its limit in bytes (0 when
/// there is none). Any output pointer may be null.
pub export fn nomadfs_cache_info(node: ?*NodeHandle, out_bytes: ?*u64, out_blocks: ?*u64, out_limit: ?*u64) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    const info = nomadfs.settings.cacheInfo(allocator, self.config, &self.node) catch return storage_disabled;
    if (out_bytes) |p| p.* = info.bytes;
    if (out_blocks) |p| p.* = info.blocks;
    if (out_limit) |p| p.* = info.limit_mb * 1024 * 1024;
    return nomadfs_ok;
}

/// Empties the read cache; writes the bytes freed to `out_freed` (may be
/// null). Blocks this device keeps are not touched.
pub export fn nomadfs_cache_clear(node: ?*NodeHandle, out_freed: ?*u64) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    const freed = nomadfs.settings.cacheClear(allocator, self.config, &self.node) catch |err| return if (err == error.StorageDisabled) storage_disabled else internal_error;
    if (out_freed) |p| p.* = freed;
    return nomadfs_ok;
}

/// Sets the read cache limit, in MiB; 0 removes it. Evicts at once when
/// the cache is over the new limit, and saves it in the config (`cache_mb`)
/// so it holds after a restart (settings.cacheLimit).
pub export fn nomadfs_cache_set_limit(node: ?*NodeHandle, limit_mb: u64) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    nomadfs.settings.cacheLimit(allocator, self.config_path, &self.node, limit_mb) catch |err| return switch (err) {
        error.StorageDisabled => storage_disabled,
        error.InvalidLimit => invalid_argument,
        else => internal_error,
    };
    return nomadfs_ok;
}

/// The photos timeline below `folder` (NULL or "": the whole swarm folder)
/// as JSON: `{"generation","total","photos","videos","mtimes":[…],
/// "folders":[{"path","count"}]}` (fs/photos.zig, the same every front end
/// gets). NULL on failure; callers free it with `nomadfs_free`.
pub export fn nomadfs_photos_index_json(node: ?*NodeHandle, folder: ?[*:0]const u8) ?[*:0]u8 {
    const self = acquireHandle(node) orelse return null;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const index = self.node.photosIndex(arena, .{ .folder = spanSlice(folder) orelse "" }) catch return null;
    const json = photos.indexJson(arena, index) catch return null;
    return allocator.dupeZ(u8, json) catch null;
}

/// `count` items (500 at most) of that timeline from `start`, as JSON:
/// `{"generation","total","items":[{"index","path","name","cid","author",
/// "size","mtime","kind","thumb"}]}`. `generation` is the index's: once
/// the folder changed since, the answer is `{"error":"Stale"}` (ask for
/// the index again); 0 takes the timeline as it is now. NULL on any other
/// failure; callers free it with `nomadfs_free`.
pub export fn nomadfs_photos_json(node: ?*NodeHandle, folder: ?[*:0]const u8, generation: u64, start: u32, count: u32) ?[*:0]u8 {
    const self = acquireHandle(node) orelse return null;
    defer releaseHandle(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = self.node.photosPage(arena, generation, .{ .folder = spanSlice(folder) orelse "" }, start, count) catch |err| switch (err) {
        error.Stale => return allocator.dupeZ(u8, stale_json) catch null,
        else => return null,
    };
    const json = photos.pageJson(arena, page) catch return null;
    return allocator.dupeZ(u8, json) catch null;
}

const photos = nomadfs.fs.photos;
/// What `nomadfs_photos_json` answers for a generation that has passed.
const stale_json = "{\"error\":\"Stale\"}";

/// How long `nomadfs_thumbnail` waits for a decode.
const thumb_deadline_ms = 4000;

/// Writes the thumbnail (a small JPEG) of the swarm folder file with the
/// hex content ID `cid_hex` to `out_path`, created or truncated.
/// `author_hex` is the device that wrote the file, as the photos JSON
/// gives it (NULL: unknown). `nomadfs_ok` when written; `not_found` when
/// none can be made of this file (the app shows a placeholder);
/// `unavailable` when one is being made or the file isn't here (ask
/// again later). The same service as every front end: the node's
/// `thumbnail`.
pub export fn nomadfs_thumbnail(node: ?*NodeHandle, cid_hex: ?[*:0]const u8, author_hex: ?[*:0]const u8, out_path: ?[*:0]const u8) c_int {
    const self = acquireHandle(node) orelse return invalid_argument;
    defer releaseHandle(self);
    const cid = parseCid(spanSlice(cid_hex) orelse return invalid_argument) catch return invalid_argument;
    const author: [32]u8 = if (spanSlice(author_hex)) |hex| parseCid(hex) catch return invalid_argument else @splat(0);
    const path = spanSlice(out_path) orelse return invalid_argument;

    self.mutex.lock();
    defer self.mutex.unlock();
    // No name here: the file's first bytes say what it is.
    const found = self.node.thumbnail(allocator, cid, author, .other, thumb_deadline_ms) catch |err| return mapError(err);
    const len = switch (found) {
        .jpeg_len => |n| n,
        .none => return not_found,
        .pending, .unavailable => return unavailable,
    };
    // Evicted between the two: as if it weren't here.
    const jpeg = self.node.thumbBytes(allocator, cid, len) catch |err| return if (err == error.FileNotFound) unavailable else mapError(err);
    defer allocator.free(jpeg);
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = jpeg }) catch {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        return internal_error;
    };
    return nomadfs_ok;
}

/// Releases a string returned by this API.
pub export fn nomadfs_free(ptr: ?*anyopaque) void {
    const p = ptr orelse return;
    const s: [*:0]u8 = @ptrCast(@alignCast(p));
    allocator.free(std.mem.span(s));
}

fn parseCid(text: []const u8) ![32]u8 {
    if (text.len != 64) return error.InvalidCid;
    var root: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&root, text);
    return root;
}

fn hexCid(cid: [32]u8) ![*:0]u8 {
    const out = try allocator.allocSentinel(u8, 64, 0);
    errdefer allocator.free(out);
    const hex = std.fmt.bytesToHex(cid, .lower);
    @memcpy(out[0..64], &hex);
    return out;
}

const FileReader = nomadfs.storage.FileReader;

// @atlas allow: the writing counterpart of storage.FileReader, same cursor fields
const FileWriter = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,

    pub fn writeAll(self: *FileWriter, bytes: []const u8) std.Io.File.WritePositionalError!void {
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
    }
};

const testing = std.testing;

/// Writes a minimal config pointing both nodes at isolated dirs/ports.
fn writeConfig(path: []const u8, nickname: []const u8, port: u16, data_dir: []const u8, key_dir: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print(
        \\[node]
        \\nickname = "{s}"
        \\swarm_key = "4090e76685f6f17bbe398fd4b2f12945168aaaa64107b7e57fe72dffa2c9436e"
        \\key_path = "{s}/node.key"
        \\
        \\[storage]
        \\enabled = true
        \\storage_path = "{s}"
        \\
        \\[network]
        \\port = {d}
        \\transport = "tcp"
        \\bootstrap_peers = []
        \\upnp_enabled = false
        \\enable_mdns = false
        \\
    , .{ nickname, key_dir, data_dir, port });
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writePositionalAll(io, out.written(), 0);
}

fn cleanupFiles(io: std.Io, paths: []const []const u8) void {
    for (paths) |p| std.Io.Dir.cwd().deleteFile(io, p) catch {};
}

test "a node back up reaches a known device fast, past dead ones and a dead bootstrap peer" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_redial_a", "test_redial_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    for (dirs) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    const cfg_paths = [_][]const u8{ "test_redial_a.conf", "test_redial_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13210, "test_redial_a/data", "test_redial_a");
    try writeConfig(cfg_paths[1], "b", 13211, "test_redial_b/data", "test_redial_b");

    const node_a = nomadfs_node_new("test_redial_a.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_a);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
    const node_b = nomadfs_node_new("test_redial_b.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_b);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_b));

    // What b remembers: six devices gone for good, each with two addresses
    // that never answer, and a, seen longest ago.
    const a_id = node_a.node.connection_manager.node_id;
    const known = &node_b.node.reconnect.known_peers;
    for (0..7) |i| {
        var peer: @TypeOf(known.entries.items[0]) = .{ .id = .{ .bytes = [_]u8{@intCast(i + 1)} ** 32 }, .last_seen = @intCast(100 - i), .count = 2 };
        for (peer.addrs[0..2], 0..) |*addr, j| addr.* = nomadfs.net.compat.Address.initIp4(.{ 10, 255, @intCast(i), @intCast(j + 1) }, 9);
        if (i == 6) peer.id = a_id;
        if (i == 6) peer.addrs[1] = nomadfs.net.compat.Address.initIp4(.{ 127, 0, 0, 1 }, 13210);
        try known.entries.append(known.allocator, peer);
    }
    // Paired with a and with the first dead one: those two are listed.
    const trust = node_b.node.trust_store;
    const identity = @import("../device/identity.zig").Identity;
    _ = try trust.upsert((try identity.fromSeed([_]u8{0x11} ** 32)).publicKey(), node_a.node.connection_manager.identity_key.public_key, "A", 1);

    const started = nomadfs.sync.monotonicMillis();
    // Port 1 refuses: a bootstrap peer that is down.
    try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(node_b, "tcp://127.0.0.1:1".ptr));
    while (!node_b.node.connection_manager.isConnected(a_id)) {
        // One dead device after another took 6 s each, after 4 s of retries.
        if (nomadfs.sync.monotonicMillis() - started > 2000) return error.TestTimeout;
        nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    }
    const list = try node_b.node.knownDevices(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 1), list.len); // the dead ones have no name to show
    try testing.expectEqualStrings("A", list[0].member.labelSlice());
    try testing.expectEqual(.connected, list[0].state);
}

test "a new network retries a bootstrap peer that never answered" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_newnet_a", "test_newnet_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    for (dirs) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    const cfg_paths = [_][]const u8{ "test_newnet_a.conf", "test_newnet_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13220, "test_newnet_a/data", "test_newnet_a");
    try writeConfig(cfg_paths[1], "b", 13221, "test_newnet_b/data", "test_newnet_b");
    const node_b = nomadfs_node_new("test_newnet_b.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_b);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_b));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(node_b, "tcp://127.0.0.1:13220".ptr));
    const manager = node_b.node.connection_manager;
    const Rounds = struct {
        fn done(node: *NodeHandle) u32 {
            return node.node.discoveryStatus().completed_rounds;
        }
        // As the connection manager does when it finds another network.
        fn newNetwork(node: *NodeHandle) void {
            _ = node.node.connection_manager.network_changes.fetchAdd(1, .acq_rel);
            node.node.connection_manager.on_news.?.ring();
        }
    };
    // Past the rounds that try it anyway: each new network starts one.
    var waited: usize = 0;
    while (Rounds.done(node_b) < 6) : (waited += 1) {
        if (waited > 1500) return error.TestTimeout;
        const before = Rounds.done(node_b);
        if (before > 0) Rounds.newNetwork(node_b);
        for (0..50) |_| if (Rounds.done(node_b) == before) nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    }
    const node_a = nomadfs_node_new("test_newnet_a.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_a);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
    Rounds.newNetwork(node_b);
    const started = nomadfs.sync.monotonicMillis();
    while (!manager.isConnected(node_a.node.connection_manager.node_id)) {
        if (nomadfs.sync.monotonicMillis() - started > 3000) return error.TestTimeout;
        nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    }
}

test "a device at rest is left alone, still answers, and is told apart at once" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_rest_a", "test_rest_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    for (dirs) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    const cfg_paths = [_][]const u8{ "test_rest_a.conf", "test_rest_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13230, "test_rest_a/data", "test_rest_a");
    try writeConfig(cfg_paths[1], "phone", 13231, "test_rest_b/data", "test_rest_b");
    const node_a = nomadfs_node_new("test_rest_a.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_a);
    const phone = nomadfs_node_new("test_rest_b.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(phone);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(phone));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(phone, "tcp://127.0.0.1:13230".ptr));
    const phone_id = phone.node.connection_manager.node_id;
    const dht = node_a.node.discovery_node;
    const Wait = struct {
        fn until(d: anytype, id: anytype, want: bool) !void {
            for (0..400) |_| {
                if (d.leaveAlone(id) == want and d.manager.isConnected(id)) return;
                nomadfs.sync.sleep(10 * std.time.ns_per_ms);
            }
            return error.TestTimeout;
        }
    };
    try Wait.until(dht, phone_id, false);
    // The app goes to the background: the other hears it now, not with the
    // phone's next round, which is minutes away.
    phone.node.setResting(true);
    try Wait.until(dht, phone_id, true);
    // Asked something, it answers as ever.
    const conn = node_a.node.connection_manager.existingConnection(phone_id) orelse return error.TestUnexpectedResult;
    defer conn.deinit();
    const began = nomadfs.sync.monotonicMillis();
    try dht.ping(conn);
    try testing.expect(nomadfs.sync.monotonicMillis() - began < 1000);
    phone.node.setResting(false);
    try Wait.until(dht, phone_id, false);
}

test "a read just after the app is reopened waits for the device to be back" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_back_a", "test_back_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    for (dirs) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    const cfg_paths = [_][]const u8{ "test_back_a.conf", "test_back_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13250, "test_back_a/data", "test_back_a");
    try writeConfig(cfg_paths[1], "phone", 13251, "test_back_b/data", "test_back_b");
    const phone = nomadfs_node_new("test_back_b.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(phone);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(phone));
    const manager = phone.node.connection_manager;

    const text = "\x00what a keeps";
    const cid = nomadfs.storage.block.Block.new(text).cid;
    var a_id: nomadfs.net.id.NodeID = undefined;
    {
        const node_a = nomadfs_node_new("test_back_a.conf".ptr) orelse return error.TestUnexpectedResult;
        defer nomadfs_node_free(node_a);
        a_id = node_a.node.connection_manager.node_id;
        try node_a.node.block_manager.store.?.put(nomadfs.storage.block.Block.new(text));
        try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
        try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(phone, "tcp://127.0.0.1:13250".ptr));
        for (0..400) |_| {
            if (manager.isConnected(a_id)) break;
            nomadfs.sync.sleep(10 * std.time.ns_per_ms);
        } else return error.TestTimeout;
    }
    phone.node.setResting(true);
    for (0..400) |_| {
        if (!manager.isConnected(a_id)) break;
        nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    } else return error.TestTimeout;

    var remote = nomadfs.fs.Remote{ .block_manager = phone.node.block_manager, .peer = a_id };
    // At any other time a device that is away is told at once.
    manager.settling_until.store(0, .release);
    var began = nomadfs.sync.monotonicMillis();
    try testing.expectError(error.HoldersUnreachable, remote.loader().load(&cid, testing.allocator));
    try testing.expect(nomadfs.sync.monotonicMillis() - began < 1500);

    const Late = struct {
        fn start(out: *?*NodeHandle) void {
            nomadfs.sync.sleep(1500 * std.time.ns_per_ms);
            const node = nomadfs_node_new("test_back_a.conf".ptr) orelse return;
            _ = nomadfs_node_run(node);
            out.* = node;
        }
    };
    var again: ?*NodeHandle = null;
    phone.node.setResting(false);
    const late = try std.Thread.spawn(.{}, Late.start, .{&again});
    defer if (again) |node| nomadfs_node_free(node);
    began = nomadfs.sync.monotonicMillis();
    const read = remote.loader().load(&cid, testing.allocator);
    late.join();
    const bytes = try read;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(text, bytes);
    try testing.expect(nomadfs.sync.monotonicMillis() - began < 6000);
}

test "an edit reaches a device at rest at once, and it is not asked again for it" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_edit_a", "test_edit_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    for (dirs) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    const cfg_paths = [_][]const u8{ "test_edit_a.conf", "test_edit_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13240, "test_edit_a/data", "test_edit_a");
    try writeConfig(cfg_paths[1], "phone", 13241, "test_edit_b/data", "test_edit_b");
    const node_a = nomadfs_node_new("test_edit_a.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(node_a);
    const phone = nomadfs_node_new("test_edit_b.conf".ptr) orelse return error.TestUnexpectedResult;
    defer nomadfs_node_free(phone);
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(phone));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(phone, "tcp://127.0.0.1:13240".ptr));
    const a = node_a.node.swarm.?;
    const b = phone.node.swarm.?;
    const Wait = struct {
        fn step(from: anytype, to: anytype) !void {
            for (0..600) |_| {
                if (std.mem.eql(u8, &from.digestUnder(""), &to.digestUnder(""))) return;
                nomadfs.sync.sleep(10 * std.time.ns_per_ms);
            }
            return error.TestTimeout;
        }
    };
    const dht = node_a.node.discovery_node;
    const phone_id = phone.node.connection_manager.node_id;
    for (0..400) |_| {
        if (dht.manager.isConnected(phone_id) and !a.awaitingFirstSync() and !b.awaitingFirstSync()) break;
        nomadfs.sync.sleep(20 * std.time.ns_per_ms);
    }
    phone.node.setResting(true);
    for (0..400) |_| if (!dht.leaveAlone(phone_id)) nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    try testing.expect(dht.leaveAlone(phone_id));

    // The phone's own round is a minute away: a's question tells it.
    try a.makeDir("", "Trip");
    a.syncSoon();
    try Wait.step(a, b);
    // And a knows the phone has it now, or leaves it alone meanwhile.
    _ = try a.syncNow();
    const sent = node_a.node.connection_manager.trafficTotals().sent;
    for (0..5) |_| _ = try a.syncNow();
    try testing.expect(node_a.node.connection_manager.trafficTotals().sent - sent < 600);
}

test "mobile: two nodes put and retrieve a file through the C ABI" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dirs = [_][]const u8{ "test_mobile_a", "test_mobile_b" };
    for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};
    defer for (dirs) |d| std.Io.Dir.cwd().deleteTree(io, d) catch {};

    try std.Io.Dir.cwd().createDirPath(io, dirs[0]);
    try std.Io.Dir.cwd().createDirPath(io, dirs[1]);
    const cfg_paths = [_][]const u8{ "test_mobile_a.conf", "test_mobile_b.conf" };
    defer cleanupFiles(io, &cfg_paths);
    try writeConfig(cfg_paths[0], "a", 13200, "test_mobile_a/data", "test_mobile_a");
    try writeConfig(cfg_paths[1], "b", 13201, "test_mobile_b/data", "test_mobile_b");

    const node_a = nomadfs_node_new("test_mobile_a.conf".ptr);
    try testing.expect(node_a != null);
    const node_b = nomadfs_node_new("test_mobile_b.conf".ptr);
    try testing.expect(node_b != null);
    defer {
        nomadfs_node_free(node_a);
        nomadfs_node_free(node_b);
    }

    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_a));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_run(node_b));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_bootstrap(node_b, "tcp://127.0.0.1:13200,127.0.0.1:13201".ptr));
    nomadfs.sync.sleep(300 * std.time.ns_per_ms);

    // Put a file on node B and read it back from node A.
    const in_bytes = "c-abi payload " ** 2000;
    {
        var file = try std.Io.Dir.cwd().createFile(io, "test_mobile_payload.bin", .{});
        defer file.close(io);
        try file.writePositionalAll(io, in_bytes, 0);
    }
    defer cleanupFiles(io, &.{"test_mobile_payload.bin"});

    const cid = nomadfs_put_file(node_b, "test_mobile_payload.bin".ptr);
    try testing.expect(cid != null);
    defer nomadfs_free(@ptrCast(@alignCast(cid.?)));

    try testing.expectEqual(nomadfs_ok, nomadfs_get_file(node_a, cid, "test_mobile_out.bin".ptr));
    defer cleanupFiles(io, &.{"test_mobile_out.bin"});

    var out_file = try std.Io.Dir.cwd().openFile(io, "test_mobile_out.bin", .{});
    defer out_file.close(io);
    const out = try testing.allocator.alloc(u8, in_bytes.len);
    defer testing.allocator.free(out);
    _ = try out_file.readPositionalAll(io, out, 0);
    try testing.expectEqualSlices(u8, in_bytes, out);

    // A malformed CID is refused, and a bogus path yields null.
    try testing.expectEqual(invalid_argument, nomadfs_get_file(node_a, "zzz", "test_mobile_out.bin".ptr));
    try testing.expect(nomadfs_put_file(node_b, "/definitely/not/here.queries".ptr) == null);

    // Device IDs are printable hex.
    var device_id: [65]u8 = undefined;
    try testing.expectEqual(nomadfs_ok, nomadfs_node_device_id(node_a, &device_id, device_id.len));
    for (device_id[0..64]) |c| try testing.expect(std.ascii.isHex(c));
    try testing.expectEqual(@as(u8, 0), device_id[64]);

    try testing.expectEqual(nomadfs_ok, nomadfs_node_stop(node_b));
    try testing.expectEqual(nomadfs_ok, nomadfs_node_stop(node_a));
    try testing.expectEqual(unavailable, nomadfs_node_run(node_a));
}

test "mobile: the photos timeline as JSON, and a stale page" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "test_mobile_photos";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = "test_mobile_photos.conf";
    defer cleanupFiles(io, &.{path});
    try writeConfig(path, "photos", 13203, dir ++ "/data", dir);
    const handle = nomadfs_node_new(path.ptr) orelse return error.NodeNotCreated;
    defer nomadfs_node_free(handle);
    _ = try handle.node.swarm.?.putBytes("Camera/a.jpg", "a", null);
    try handle.node.swarm.?.setMtime("Camera/a.jpg", 1_700_000_000);

    const index = nomadfs_photos_index_json(handle, null) orelse return error.NoIndex;
    defer nomadfs_free(@ptrCast(index));
    const Index = struct { generation: u64, total: u32, mtimes: []const u64 };
    const parsed = try std.json.parseFromSlice(Index, testing.allocator, std.mem.span(index), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 1), parsed.value.total);
    try testing.expectEqualSlices(u64, &.{1_700_000_000}, parsed.value.mtimes);

    const page = nomadfs_photos_json(handle, "Camera", parsed.value.generation, 0, 10) orelse return error.NoPage;
    defer nomadfs_free(@ptrCast(page));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(page), "\"path\":\"Camera/a.jpg\"") != null);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(page), "\"thumb\":\"unknown\"") != null);

    const stale = nomadfs_photos_json(handle, "", parsed.value.generation + 1, 0, 10) orelse return error.NoPage;
    defer nomadfs_free(@ptrCast(stale));
    try testing.expectEqualStrings(stale_json, std.mem.span(stale));
    try testing.expect(nomadfs_photos_index_json(null, null) == null);
}

test "mobile: folder calls validate arguments and clear the summary output" {
    var sentinel: [1:0]u8 = .{'x'};
    var summary: ?[*:0]u8 = &sentinel;
    try testing.expectEqual(invalid_argument, nomadfs_get_swarm_folder(null, "", "out", null, null, null, &summary));
    try testing.expect(summary == null);
    try testing.expectEqual(invalid_argument, nomadfs_get_swarm_folder(null, "", "out", null, null, null, null));
    try testing.expectEqual(invalid_argument, nomadfs_get_share_folder(null, "00", "a" ** 64, "out", null, null, null, &summary));
    try testing.expectEqual(invalid_argument, nomadfs_get_share_folder(null, "a" ** 64, "z" ** 64, "out", null, null, null, &summary));
    try testing.expectEqual(invalid_argument, nomadfs_cancel_folders(null));
}

test "mobile: swarm folder copy, progress, and cancellation of overlapping transfers" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "test_mobile_folders";
    const config = dir ++ "/nomadfs.conf";
    const output = dir ++ "/copy";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    try writeConfig(config, "folders", 13206, dir ++ "/data", dir);
    const handle = nomadfs_node_new(config) orelse return error.NodeNotCreated;
    defer nomadfs_node_free(handle);
    _ = try handle.node.swarm.?.putBytes("Trip/notes/week.txt", "hello", null);
    try handle.node.swarm.?.makeDir("Trip", "empty");

    const Callbacks = struct {
        handle: *NodeHandle,
        inner_status: ?c_int = null,
        cancel_status: ?c_int = null,
        new_status: ?c_int = null,
        new_summary: ?[*:0]u8 = null,
        files_total: u32 = 0,
        bytes_total: u64 = 0,

        fn outer(ctx: ?*anyopaque, _: u32, files_total: u32, _: u64, bytes_total: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.files_total = files_total;
            self.bytes_total = bytes_total;
            if (self.inner_status != null) return;
            var summary: ?[*:0]u8 = null;
            self.inner_status = nomadfs_get_swarm_folder(self.handle, "Trip", dir ++ "/inner", null, inner, self, &summary);
            nomadfs_free(summary);
            self.new_status = nomadfs_get_swarm_folder(self.handle, "Trip", output, null, null, null, &self.new_summary);
        }

        fn inner(ctx: ?*anyopaque, _: u32, _: u32, _: u64, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.cancel_status = nomadfs_cancel_folders(self.handle);
        }
    };

    var callbacks: Callbacks = .{ .handle = handle };
    var summary: ?[*:0]u8 = null;
    const status = nomadfs_get_swarm_folder(handle, "Trip", dir ++ "/outer", null, Callbacks.outer, &callbacks, &summary);
    defer nomadfs_free(summary);
    defer nomadfs_free(callbacks.new_summary);
    try testing.expectEqual(canceled, status);
    try testing.expectEqualStrings(
        "{\"files\":0,\"bytes\":0,\"failed\":0,\"failed_paths\":[],\"first_error\":\"Canceled\",\"cleanup_failed\":false}",
        std.mem.span(summary orelse return error.NoSummary),
    );
    try testing.expectEqual(@as(?c_int, nomadfs_ok), callbacks.cancel_status);
    try testing.expectEqual(@as(?c_int, canceled), callbacks.inner_status);
    try testing.expectEqual(@as(?c_int, nomadfs_ok), callbacks.new_status);
    try testing.expectEqualStrings(
        "{\"files\":1,\"bytes\":5,\"failed\":0,\"failed_paths\":[],\"first_error\":null,\"cleanup_failed\":false}",
        std.mem.span(callbacks.new_summary orelse return error.NoSummary),
    );
    try testing.expectEqual(@as(u32, 1), callbacks.files_total);
    try testing.expectEqual(@as(u64, 5), callbacks.bytes_total);
    try testing.expectError(error.FileNotFound, cwd.statFile(io, dir ++ "/outer", .{}));
    try testing.expectError(error.FileNotFound, cwd.statFile(io, dir ++ "/inner", .{}));
    try testing.expectEqual(.directory, (try cwd.statFile(io, output ++ "/empty", .{})).kind);
    const contents = try cwd.readFileAlloc(io, output ++ "/notes/week.txt", testing.allocator, .limited(32));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("hello", contents);

    var existing_summary: ?[*:0]u8 = null;
    try testing.expectEqual(already_exists, nomadfs_get_swarm_folder(handle, "Trip", output, null, null, null, &existing_summary));
    defer nomadfs_free(existing_summary);
}

test "mobile: a cancel token set before either folder call takes effect" {
    const token = nomadfs_cancel_new() orelse return error.OutOfMemory;
    defer nomadfs_cancel_free(token);
    nomadfs_cancel_set(token);

    var summary: ?[*:0]u8 = null;
    try testing.expectEqual(canceled, nomadfs_get_swarm_folder(null, "", "out", token, null, null, &summary));
    try testing.expect(summary == null);
    try testing.expectEqual(canceled, nomadfs_get_share_folder(null, "a" ** 64, "b" ** 64, "out", token, null, null, &summary));
    try testing.expect(summary == null);
}

test "mobile: a second thread can cancel or free during a folder copy" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "test_mobile_folder_threads";
    const config = dir ++ "/nomadfs.conf";
    const output = dir ++ "/copy";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    try writeConfig(config, "folder-threads", 13207, dir ++ "/data", dir);

    const Copy = struct {
        node: *NodeHandle,
        token: *NomadCancel,
        entered: NomadCancel = .init(false),
        saw_cancel: bool = false,
        status: c_int = internal_error,

        fn waitFor(flag: *NomadCancel) bool {
            for (0..2000) |_| {
                if (flag.load(.acquire)) return true;
                sync.sleep(std.time.ns_per_ms);
            }
            return false;
        }

        fn progress(ctx: ?*anyopaque, _: u32, _: u32, _: u64, _: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.entered.swap(true, .acq_rel)) return;
            // Bound the wait so cancel-after-wait regressions fail instead of hanging.
            self.saw_cancel = waitFor(self.token);
            if (!self.saw_cancel) nomadfs_cancel_set(self.token);
        }

        fn run(self: *@This()) void {
            var summary: ?[*:0]u8 = null;
            defer nomadfs_free(summary);
            self.status = nomadfs_get_swarm_folder(self.node, "Trip", output, self.token, progress, self, &summary);
        }
    };

    for ([_]enum { token, stop, free }{ .token, .stop, .free }) |action| {
        const node = nomadfs_node_new(config) orelse return error.NodeNotCreated;
        var retired = false;
        defer if (!retired) nomadfs_node_free(node);
        if (action == .token) _ = try node.node.swarm.?.putBytes("Trip/notes.txt", "hello", null);
        const token = nomadfs_cancel_new() orelse return error.OutOfMemory;
        defer nomadfs_cancel_free(token);
        var copy: Copy = .{ .node = node, .token = token };
        const thread = try std.Thread.spawn(.{}, Copy.run, .{&copy});
        const entered = Copy.waitFor(&copy.entered);
        const stop_status = switch (action) {
            .token => blk: {
                nomadfs_cancel_set(token);
                break :blk nomadfs_ok;
            },
            .stop => nomadfs_node_stop(node),
            .free => blk: {
                nomadfs_node_free(node);
                retired = true;
                break :blk nomadfs_ok;
            },
        };
        thread.join();
        try testing.expect(entered);
        try testing.expectEqual(nomadfs_ok, stop_status);
        try testing.expect(copy.saw_cancel);
        try testing.expectEqual(canceled, copy.status);
        try testing.expectError(error.FileNotFound, cwd.statFile(io, output, .{}));
    }
}

test "mobile: folder errors retain actionable status codes" {
    const cases = .{
        .{ error.NoSpaceLeft, no_space },
        .{ error.DiskQuota, no_space },
        .{ error.AccessDenied, permission_denied },
        .{ error.PermissionDenied, permission_denied },
        .{ error.InvalidName, invalid_data },
        .{ error.UnsupportedName, invalid_data },
        .{ error.InvalidManifest, invalid_data },
        .{ error.NotADirectory, invalid_argument },
        .{ error.Canceled, canceled },
        .{ error.PathAlreadyExists, already_exists },
        .{ error.Unexpected, internal_error },
    };
    inline for (cases) |pair| try testing.expectEqual(pair[1], mapError(pair[0]));
}

test "mobile: a thumbnail written to a file, none for a format no decoder reads" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "test_mobile_thumbs";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = "test_mobile_thumbs.conf";
    defer cleanupFiles(io, &.{path});
    try writeConfig(path, "thumbs", 13204, dir ++ "/data", dir);
    const handle = nomadfs_node_new(path.ptr) orelse return error.NodeNotCreated;
    defer nomadfs_node_free(handle);
    const image = nomadfs.codec.image;
    const picture = try image.testing.gradientJpeg(testing.allocator, 640, 480, 2);
    defer testing.allocator.free(picture);
    const made = (try handle.node.swarm.?.putBytes("Camera/a.jpg", picture, null)).cid;
    const heic = (try handle.node.swarm.?.putBytes("Camera/b.heic", "\x00\x00\x00\x18ftypheic\x00\x00\x00\x00", null)).cid;
    const made_hex = try hexCid(made);
    defer nomadfs_free(@ptrCast(made_hex));
    const heic_hex = try hexCid(heic);
    defer nomadfs_free(@ptrCast(heic_hex));

    const out = dir ++ "/t.jpg";
    try testing.expectEqual(nomadfs_ok, nomadfs_thumbnail(handle, made_hex, null, out.ptr));
    const jpeg = try std.Io.Dir.cwd().readFileAlloc(io, out, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(jpeg);
    const dims = try image.info(jpeg);
    try testing.expectEqual(@as(u32, 320), dims.width);
    try testing.expectEqual(@as(u32, 240), dims.height);
    // The page says so from now on.
    const page = nomadfs_photos_json(handle, "", 0, 0, 10) orelse return error.NoPage;
    defer nomadfs_free(@ptrCast(page));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(page), "\"thumb\":\"ready\"") != null);

    try testing.expectEqual(not_found, nomadfs_thumbnail(handle, heic_hex, made_hex, out.ptr));
    // A file this device doesn't have.
    try testing.expectEqual(unavailable, nomadfs_thumbnail(handle, "ee" ** 32, null, out.ptr));
    try testing.expectEqual(invalid_argument, nomadfs_thumbnail(handle, "zz", null, out.ptr));
    try testing.expectEqual(invalid_argument, nomadfs_thumbnail(handle, made_hex, "abc", out.ptr));
    try testing.expectEqual(invalid_argument, nomadfs_thumbnail(handle, made_hex, null, null));
    try testing.expectEqual(invalid_argument, nomadfs_thumbnail(null, made_hex, null, out.ptr));
}

test "mobile: a dial that timed out is reported as unavailable" {
    try std.testing.expectEqual(unavailable, mapError(error.ConnectionTimedOut));
}

test "mobile: CID parsing requires exactly 64 hex characters" {
    try testing.expectError(error.InvalidCid, parseCid(""));
    try testing.expectError(error.InvalidCid, parseCid("aa"));
    try testing.expectError(error.InvalidCid, parseCid("a" ** 63));
    try testing.expectError(error.InvalidCid, parseCid("a" ** 65));
    try testing.expectError(error.InvalidCharacter, parseCid("z" ** 64));
    try testing.expectEqualSlices(u8, &([_]u8{0xaa} ** 32), &(try parseCid("a" ** 64)));
}

test "mobile: retiring a handle waits for pinned calls and rejects new calls" {
    var self: NodeHandle = undefined;
    self.refs = 0;
    self.next = null;
    self.folders_mutex = .{};
    self.folders = .{};
    self.folders_closed = false;
    registerHandle(&self);
    const pinned = acquireHandle(&self).?;
    var finished = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(handle: *NodeHandle, done: *std.atomic.Value(bool)) void {
            std.debug.assert(retireHandle(handle) == handle);
            done.store(true, .release);
        }
    }.run, .{ &self, &finished });
    // Wait for retirement to remove the handle; our pin keeps it alive.
    while (acquireHandle(&self)) |extra| {
        releaseHandle(extra);
        sync.sleep(std.time.ns_per_ms);
    }
    try testing.expect(!finished.load(.acquire));
    releaseHandle(pinned);
    worker.join();
    try testing.expect(finished.load(.acquire));
    try testing.expect(retireHandle(&self) == null);
}

test "mobile: listener startup failure never reports success on later runs" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "test_mobile_start_failure";
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = "test_mobile_start_failure.conf";
    defer cleanupFiles(io, &.{path});
    try writeConfig(path, "fail", 13202, dir ++ "/data", dir);
    var config = try nomadfs.config.parseConfig(allocator, path);
    config.network.transport = .quic;
    const handle = try nodeNewInternal(config, "");
    defer nomadfs_node_free(handle);
    try testing.expectEqual(unavailable, nomadfs_node_run(handle));
    try testing.expectEqual(unavailable, nomadfs_node_run(handle));
}
