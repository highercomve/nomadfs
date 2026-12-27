//! The folders this device shares. Each share is a local folder under a
//! name; a background thread rescans them (scan.zig) so each share's root
//! CID follows the folder. Peers read the current roots with GET_SHARES:
//! the listing is a dir block whose entries are the shares themselves, so it
//! decodes and validates exactly like any directory.
//!
//! Only metadata moves when a share is listed or rescanned. File bytes stay
//! in the local block store until a peer asks for them by CID.

const std = @import("std");
const sync = @import("../sync.zig");
const storage = @import("../storage/mod.zig");
const codec = storage.dag.codec;
const scan = @import("scan.zig");
const filestore = @import("filestore.zig");
const scan_cache = @import("scan_cache.zig");

pub const Share = struct {
    name: []const u8,
    path: []const u8,
    /// Null until the first scan has something to show: a first scan
    /// publishes what it has scanned so far as it goes, so a large folder
    /// is listed (and filling in) within seconds.
    root: ?codec.Cid = null,
    /// When it is next looked at (monotonic ms).
    rest_until_ms: i64 = 0,
    /// The first scan is still running: `root` is partial.
    indexing: bool = false,
    size: u64 = 0,
    files: u64 = 0,
    scanned_at: u64 = 0,
    generation: u64 = 0,
    /// Why the last scan failed, until one succeeds.
    scan_error: ?anyerror = null,
};

pub const ShareIndex = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    scanner: scan.Scanner,
    /// Serves shared files' leaves from the files (store.external).
    files: filestore.Filestore,
    store: *storage.engine.StorageEngine,
    /// Sorted by name. Guarded by `mutex`.
    shares: std.ArrayList(Share) = .empty,
    mutex: sync.Mutex = .{},
    /// Bumped when a share is added, removed or moved to another path:
    /// a collection that snapshotted the old set skips. A rescan that
    /// publishes a new root leaves it alone (a share that keeps changing
    /// would make every collection skip); collectionCutoff spares that
    /// scan's blocks by time instead. Guarded by `mutex`.
    generation: u64 = 0,
    /// The running scan's wall-clock start. Guarded by `mutex`. One value
    /// is enough: scan_mutex runs scans one at a time.
    scan_started_s: ?i64 = null,
    /// Bumped by each collection snapshot. One number, not a list per
    /// snapshot: only one collection runs at a time (the cache thread),
    /// and an overlapping one makes the older one skip, which is safe.
    collect_epoch: u64 = 0,
    /// The earliest start of a scan that published a new root since the
    /// last collection snapshot: those roots are not in the snapshot, and
    /// their first blocks may be older than the collection cutoff. Guarded
    /// by `mutex`.
    published_since_snapshot_s: ?i64 = null,
    /// Serializes scans: only one thread at a time changes a share's index.
    scan_mutex: sync.Mutex = .{},
    /// The scan cache all shares had until 0.8.4 is gone. Guarded by
    /// `scan_mutex`.
    old_cache_gone: bool = false,
    rescan_interval_ns: u64 = 30 * std.time.ns_per_s,
    /// A rescan looks at every file. A share's pause after one is at least
    /// this many times what it took, so that a share with a million files costs
    /// about 2 % of a core and not a fifth; `rescan_max_ns` at most.
    rescan_rest: u64 = 49,
    rescan_max_ns: u64 = 10 * std.time.ns_per_min,
    /// How soon a first scan lists what it has, then how often it updates.
    progress_first_ns: u64 = 1 * std.time.ns_per_s,
    progress_interval_ns: u64 = 10 * std.time.ns_per_s,
    /// The background thread (sync.Worker); its loop watches worker.running.
    worker: sync.Worker = .{},
    /// Ends the running scan, which may have hours to go (stop).
    stopping: std.atomic.Value(bool) = .init(false),
    /// Names of the shares marked for backup (they go into the swarm
    /// folder, backup_import.zig), whether or not they are shared right
    /// now. Owned; guarded by `mutex`.
    backup_names: std.ArrayList([]u8) = .empty,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, store: *storage.engine.StorageEngine) !*ShareIndex {
        const self = try allocator.create(ShareIndex);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .scanner = scan.Scanner.init(allocator, io, store),
            .files = filestore.Filestore.init(allocator, io),
            .store = store,
        };
        store.external = self.files.external();
        self.scanner.cancel = &self.stopping;
        return self;
    }

    pub fn destroy(self: *ShareIndex) void {
        self.stop();
        self.store.external = null;
        for (self.shares.items) |s| freeShare(self.allocator, s);
        self.shares.deinit(self.allocator);
        for (self.backup_names.items) |n| self.allocator.free(n);
        self.backup_names.deinit(self.allocator);
        self.scanner.deinit();
        self.files.deinit();
        self.allocator.destroy(self);
    }

    fn freeShare(allocator: std.mem.Allocator, s: Share) void {
        allocator.free(s.name);
        allocator.free(s.path);
    }

    /// Marks the share `name` for backup, or clears the mark.
    pub fn setBackup(self: *ShareIndex, name: []const u8, on: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.backup_names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) {
            if (!on) self.allocator.free(self.backup_names.orderedRemove(i));
            return;
        };
        if (on) {
            const owned = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned);
            try self.backup_names.append(self.allocator, owned);
        }
    }

    pub fn isBackup(self: *ShareIndex, name: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.backup_names.items) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    /// Shares `path` as `name`, replacing any share of that name. The
    /// folder is scanned before this returns, so it is listed right away.
    pub fn add(self: *ShareIndex, name: []const u8, path: []const u8) !void {
        try self.register(name, path);
        // From an earlier stop: the thread, if any, is over.
        if (!self.worker.isRunning()) self.stopping.store(false, .release);
        _ = self.rescanOne(name);
    }

    /// Records a share without scanning it: it is listed once the rescan
    /// thread (start) has scanned it, which it does right away. Startup
    /// uses this so a large folder never delays the node coming up.
    pub fn register(self: *ShareIndex, name: []const u8, path: []const u8) !void {
        if (!codec.isValidName(name)) return error.InvalidShareName;
        {
            // Fail early on a path that is not a readable folder.
            var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
            dir.close(self.io);
        }
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);

        var detached: ?*filestore.Table = null;
        defer if (detached) |table| table.destroy();
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const at = self.indexOf(name);
            const gen = self.generation +% 1;
            const share: Share = .{ .name = owned_name, .path = owned_path, .generation = gen };
            if (at.found) {
                detached = self.files.detach(name);
                freeShare(self.allocator, self.shares.items[at.index]);
                self.shares.items[at.index] = share;
            } else {
                try self.shares.insert(self.allocator, at.index, share);
            }
            self.generation = gen;
        }
    }

    /// Stops sharing `name`: its files are no longer served. Dir and
    /// parent blocks stay in the store.
    pub fn remove(self: *ShareIndex, name: []const u8) bool {
        var detached: ?*filestore.Table = null;
        defer if (detached) |table| table.destroy();
        self.mutex.lock();
        defer self.mutex.unlock();
        const at = self.indexOf(name);
        if (!at.found) return false;
        detached = self.files.detach(name);
        freeShare(self.allocator, self.shares.orderedRemove(at.index));
        self.generation +%= 1;
        return true;
    }

    const Position = struct { index: usize, found: bool };

    /// Caller holds `mutex`.
    fn indexOf(self: *const ShareIndex, name: []const u8) Position {
        for (self.shares.items, 0..) |s, i| {
            switch (std.mem.order(u8, s.name, name)) {
                .lt => {},
                .eq => return .{ .index = i, .found = true },
                .gt => return .{ .index = i, .found = false },
            }
        }
        return .{ .index = self.shares.items.len, .found = false };
    }

    /// Rescans every share; failures leave that share's previous root.
    pub fn rescanAll(self: *ShareIndex) void {
        self.rescan(.all);
    }

    /// `.due`: only the shares whose pause is over (Share.rest_until_ms).
    fn rescan(self: *ShareIndex, which: enum { all, due }) void {
        const now = sync.monotonicMillis();
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.shares.items) |s| {
                if (which == .due and now < s.rest_until_ms) continue;
                const copy = self.allocator.dupe(u8, s.name) catch continue;
                names.append(self.allocator, copy) catch {
                    self.allocator.free(copy);
                    continue;
                };
            }
        }
        for (names.items) |n| {
            if (self.stopping.load(.acquire)) return;
            _ = self.rescanOne(n);
        }
        if (which == .all) self.dropOldCache();
    }

    /// Every share has its own scan cache by now, made from the old one.
    fn dropOldCache(self: *ShareIndex) void {
        self.scan_mutex.lock();
        defer self.scan_mutex.unlock();
        if (self.old_cache_gone) return;
        // To the end: a share added meanwhile may need it.
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.shares.items.len == 0 or !self.files.allHaveCache(self.shares.items.len)) return;
        self.store.root_dir.deleteFile(self.io, scan_cache.old_name) catch |err| if (err != error.FileNotFound) return;
        self.old_cache_gone = true;
    }

    /// Scans one share and sets its pause. Returns how many ms went into
    /// looking at its files, which the next scan will take too, and not into
    /// hashing the changed ones.
    fn rescanOne(self: *ShareIndex, name: []const u8) u64 {
        self.scan_mutex.lock();
        defer self.scan_mutex.unlock();
        const began = sync.monotonicMillis();
        const other_before = self.scanner.hash_ms + self.scanner.load_ms;
        self.scanLocked(name);
        const took: u64 = @intCast(@max(0, sync.monotonicMillis() - began));
        const look_ms = took -| (self.scanner.hash_ms + self.scanner.load_ms - other_before);
        self.mutex.lock();
        defer self.mutex.unlock();
        const at = self.indexOf(name);
        if (at.found) self.shares.items[at.index].rest_until_ms =
            sync.monotonicMillis() + @as(i64, @intCast(self.pauseAfter(look_ms) / std.time.ns_per_ms));
        return look_ms;
    }

    /// Caller holds `scan_mutex`.
    fn scanLocked(self: *ShareIndex, name: []const u8) void {
        const snap = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const at = self.indexOf(name);
            if (!at.found) return;
            const s = self.shares.items[at.index];
            const path = self.allocator.dupe(u8, s.path) catch return;
            const table = self.files.prepare(name, path, s.generation) catch {
                self.allocator.free(path);
                return;
            };
            self.scan_started_s = sync.timestamp();
            break :blk .{
                .path = path,
                .first = s.root == null or s.indexing,
                .generation = s.generation,
                .table = table,
                .published = if (s.indexing) null else s.root,
            };
        };
        defer self.allocator.free(snap.path);
        defer self.files.release(snap.table);
        defer {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.scan_started_s = null;
        }

        self.scanner.published = snap.published;
        var progress: ProgressCtx = .{ .index = self, .name = name, .generation = snap.generation };
        if (snap.first) self.scanner.progress = .{
            .ctx = &progress,
            .reportFn = ProgressCtx.report,
            .first_ns = self.progress_first_ns,
            .interval_ns = self.progress_interval_ns,
        };
        const started = std.Io.Timestamp.now(self.io, .awake);
        const result = self.scanner.scan(&self.files, snap.table) catch |err| {
            if (self.stopping.load(.acquire)) return; // goes on at the next start
            std.debug.print("share '{s}': scan of {s} failed: {any}\n", .{ name, snap.path, err });
            self.mutex.lock();
            defer self.mutex.unlock();
            const at = self.indexOf(name);
            if (at.found and self.shares.items[at.index].generation == snap.generation)
                self.shares.items[at.index].scan_error = err;
            return;
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        const at = self.indexOf(name);
        if (!at.found) return; // removed while scanning
        if (self.stopping.load(.acquire)) return;
        const share = &self.shares.items[at.index];
        if (share.generation != snap.generation or !std.mem.eql(u8, share.path, snap.path)) return; // changed or re-added while scanning
        if (snap.first) {
            const ms = @divFloor(started.durationTo(std.Io.Timestamp.now(self.io, .awake)).nanoseconds, std.time.ns_per_ms);
            std.debug.print("share '{s}': indexed {d} files ({d} MiB) in {d} ms\n", .{ name, result.files, result.size >> 20, ms });
            if (self.files.stats(name)) |st| std.debug.print(
                "share '{s}': {d} folders, {d} chunks\n",
                .{ name, st.folders, st.chunks },
            );
        }
        self.publishRootLocked(share, result.root);
        share.size = result.size;
        share.files = result.files;
        share.indexing = false;
        share.scan_error = null;
        share.scanned_at = nowSeconds(self.io);
    }

    fn publishRootLocked(self: *ShareIndex, share: *Share, root: codec.Cid) void {
        if (share.root) |previous| {
            if (std.mem.eql(u8, &previous, &root)) return;
        }
        share.root = root;
        // Called during the scan, so scan_started_s is the publisher's start.
        if (self.scan_started_s) |started| {
            const earliest = self.published_since_snapshot_s orelse started;
            self.published_since_snapshot_s = @min(earliest, started);
        }
    }

    /// The CID of an empty dir block (put is a no-op once it is stored).
    fn emptyDir(self: *ShareIndex) !codec.Cid {
        const bytes = try codec.encodeDir(self.allocator, &.{});
        defer self.allocator.free(bytes);
        const block = storage.block.Block.new(bytes);
        try self.store.put(block);
        return block.cid;
    }

    /// A first scan's progress: the share lists what is done so far.
    const ProgressCtx = struct {
        index: *ShareIndex,
        name: []const u8,
        generation: u64,

        fn report(ctx: *anyopaque, partial: scan.Result) anyerror!void {
            const self: *ProgressCtx = @ptrCast(@alignCast(ctx));
            const index = self.index;
            index.mutex.lock();
            defer index.mutex.unlock();
            const at = index.indexOf(self.name);
            if (!at.found) return error.ScanCancelled; // removed meanwhile
            if (index.shares.items[at.index].generation != self.generation) return error.ScanCancelled;
            const share = &index.shares.items[at.index];
            index.publishRootLocked(share, partial.root);
            share.size = partial.size;
            share.files = partial.files;
            share.indexing = true;
            share.scanned_at = nowSeconds(index.io);
        }
    };

    /// A snapshot of the shares (names and paths owned by the caller; free
    /// with freeSnapshot).
    pub fn snapshot(self: *ShareIndex, allocator: std.mem.Allocator) ![]Share {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.copySharesLocked(allocator);
    }

    pub const Snapshot = struct { shares: []Share, generation: u64, epoch: u64 };

    /// Captures the shares for a collection, under one lock with the
    /// tokens collectionCutoff checks. Starts a new epoch: the scans that
    /// publish from now on are remembered until the collection claims its
    /// sweep. Free `shares` with freeSnapshot.
    pub fn collectionSnapshot(self: *ShareIndex, allocator: std.mem.Allocator) !Snapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        const out = try self.copySharesLocked(allocator);
        self.collect_epoch +%= 1;
        self.published_since_snapshot_s = null;
        return .{ .shares = out, .generation = self.generation, .epoch = self.collect_epoch };
    }

    /// Caller holds `mutex`.
    fn copySharesLocked(self: *ShareIndex, allocator: std.mem.Allocator) ![]Share {
        const out = try allocator.alloc(Share, self.shares.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |s| freeShare(allocator, s);
            allocator.free(out);
        }
        for (self.shares.items) |s| {
            var copy = s;
            copy.name = try allocator.dupe(u8, s.name);
            copy.path = allocator.dupe(u8, s.path) catch |err| {
                allocator.free(copy.name);
                return err;
            };
            out[filled] = copy;
            filled += 1;
        }
        return out;
    }

    /// Block mtimes come from the store filesystem's clock, which can lag
    /// this node's clock on network or FUSE stores and rounds to 2 s on
    /// FAT: a block a scan wrote right after it started can look older.
    pub const cutoff_slack_s: i64 = 60;

    /// After claiming a sweep: null when the share set changed since
    /// `snap` (the collection skips). Otherwise the sweep cutoff, moved
    /// back to the start of the running scan and of any scan that
    /// published a root since the snapshot (its blocks are reachable from
    /// no snapshot root), less `cutoff_slack_s`.
    pub fn collectionCutoff(self: *ShareIndex, snap: Snapshot, cutoff_s: i64) ?i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.generation != snap.generation or self.collect_epoch != snap.epoch) return null;
        var cutoff = cutoff_s;
        if (self.scan_started_s) |s| cutoff = @min(cutoff, s);
        if (self.published_since_snapshot_s) |s| cutoff = @min(cutoff, s);
        return cutoff - cutoff_slack_s;
    }

    pub fn freeSnapshot(allocator: std.mem.Allocator, shares: []Share) void {
        for (shares) |s| freeShare(allocator, s);
        allocator.free(shares);
    }

    /// The GET_SHARES reply: a dir block of the shares. One whose first
    /// scan hasn't started (shares are scanned one at a time) is listed
    /// empty with mtime 0, like the folders a scan hasn't reached
    /// (scan.zig): every share shows up at once, as "Indexing…".
    pub fn listing(self: *ShareIndex, allocator: std.mem.Allocator) ![]u8 {
        const empty = try self.emptyDir();
        self.mutex.lock();
        defer self.mutex.unlock();
        var entries: std.ArrayList(codec.DirEntry) = .empty;
        defer entries.deinit(allocator);
        for (self.shares.items) |*s| {
            const root = &(s.root orelse {
                try entries.append(allocator, .{ .name = s.name, .cid = &empty, .size = 0, .kind = .dir, .mtime = 0 });
                continue;
            });
            try entries.append(allocator, .{
                .name = s.name,
                .cid = root,
                .size = s.size,
                .kind = .dir,
                .mtime = s.scanned_at,
            });
        }
        std.mem.sort(codec.DirEntry, entries.items, {}, struct {
            fn less(_: void, a: codec.DirEntry, b: codec.DirEntry) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        return codec.encodeDir(allocator, entries.items);
    }

    /// Adapter for discovery Node.share_source.
    pub fn source(self: *ShareIndex) @import("../cluster/mod.zig").ShareSource {
        return .{ .ctx = self, .listFn = listingErased };
    }

    fn listingErased(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *ShareIndex = @ptrCast(@alignCast(ctx));
        return self.listing(allocator);
    }

    /// Starts the periodic rescan thread (idempotent).
    pub fn start(self: *ShareIndex) !void {
        self.stopping.store(false, .release);
        try self.worker.start(rescanLoop, .{self});
    }

    /// Ends the thread at once, in the middle of a scan too.
    pub fn stop(self: *ShareIndex) void {
        self.stopping.store(true, .release);
        self.worker.stop();
    }

    fn rescanLoop(self: *ShareIndex) void {
        // Scan at once: registered shares are unlisted until scanned.
        self.rescanAll();
        while (self.worker.wait(self.rescan_interval_ns)) self.rescan(.due);
    }

    fn pauseAfter(self: *const ShareIndex, scan_ms: u64) u64 {
        const rest = @min(scan_ms *| std.time.ns_per_ms *| self.rescan_rest, self.rescan_max_ns);
        return @max(self.rescan_interval_ns, rest);
    }
};

fn nowSeconds(io: std.Io) u64 {
    const now = std.Io.Timestamp.now(io, .real);
    return @intCast(@max(0, @divFloor(now.nanoseconds, std.time.ns_per_s)));
}

test "shares: the pause between rescans grows with what one takes" {
    var index: ShareIndex = undefined;
    index.rescan_interval_ns = 30 * std.time.ns_per_s;
    index.rescan_rest = 49;
    index.rescan_max_ns = 10 * std.time.ns_per_min;
    try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_s), index.pauseAfter(5));
    try std.testing.expectEqual(@as(u64, 196 * std.time.ns_per_s), index.pauseAfter(4000));
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_min), index.pauseAfter(std.math.maxInt(u64)));
}

test "shares: a slow share does not hold up the others" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "big", "small", "blocks" }) |d| try tmp.dir.createDirPath(io, d);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    index.rescan_interval_ns = 0;
    index.rescan_rest = 0;
    for ([_][]const u8{ "big", "small" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ base, name });
        defer allocator.free(path);
        try index.add(name, path);
    }
    // "big" took long: it rests, "small" is looked at again.
    index.shares.items[0].rest_until_ms = sync.monotonicMillis() + 60_000;
    for ([_][]const u8{ "big/new", "small/new" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    index.rescan(.due);
    try testing.expectEqualStrings("big", index.shares.items[0].name);
    try testing.expectEqual(@as(u64, 0), index.shares.items[0].files);
    try testing.expectEqual(@as(u64, 1), index.shares.items[1].files);
    index.rescanAll();
    try testing.expectEqual(@as(u64, 1), index.shares.items[0].files);
}

/// The dir block the last scan built for the folder at `path`, of the first share.
fn dirCid(index: *ShareIndex, path: []const u8) ?codec.Cid {
    const ix = &index.files.tables.items[0].index;
    const folder = ix.folders.at(ix.folderAt(ix.below(path).?) orelse return null);
    return if (folder.stamp == 0) null else folder.cid;
}

test "shares: a rescan writes only the dir blocks that changed" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs/same");
    try tmp.dir.createDirPath(io, "docs/moves");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/same/a.txt", .data = "alpha" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    const root = index.shares.items[0].root.?;

    const Dir = struct {
        // Whether the store has the block of the folder `path`; drops it.
        fn take(ix: *ShareIndex, t: anytype, parent: []const u8, sub: []const u8) !bool {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = if (sub.len == 0) parent else try std.fmt.bufPrint(&buf, "{s}/{s}", .{ parent, sub });
            const hex = std.fmt.bytesToHex(dirCid(ix, path).?, .lower);
            var name: [80]u8 = undefined;
            t.dir.deleteFile(testing.io, try std.fmt.bufPrint(&name, "blocks/{s}", .{hex})) catch return false;
            return true;
        }
    };
    // Nothing changed: nothing is written, so what is taken stays away.
    try testing.expect(try Dir.take(index, tmp, docs, "same"));
    index.rescanAll();
    try testing.expectEqual(root, index.shares.items[0].root.?);
    try testing.expect(!try Dir.take(index, tmp, docs, "same"));
    // A change writes that folder and the ones above it.
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/moves/b.txt", .data = "beta" });
    index.rescanAll();
    try testing.expect(!std.mem.eql(u8, &root, &index.shares.items[0].root.?));
    try testing.expect(!try Dir.take(index, tmp, docs, "same"));
    try testing.expect(try Dir.take(index, tmp, docs, "moves"));
    try testing.expect(try Dir.take(index, tmp, docs, ""));
    // Shared anew, its old blocks may have been collected: all are written.
    try testing.expect(index.remove("docs"));
    try index.add("docs", docs);
    try testing.expect(try Dir.take(index, tmp, docs, "same"));
    try testing.expect(try Dir.take(index, tmp, docs, ""));
}

test "shares: folders in one that a scan had to skip are stored again" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs/outer/inner");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/outer/inner/a.txt", .data = "alpha" });
    for (0..100) |i| {
        var name: [40]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "docs/outer/{d}", .{i}), .data = "x" });
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    const root = index.shares.items[0].root.?;

    const inner = try std.fs.path.join(allocator, &.{ docs, "outer", "inner" });
    defer allocator.free(inner);
    const outer = std.fs.path.dirname(inner).?;

    // Room for the new "inner" and the root, not for the big "outer": this
    // scan leaves that one out. Then the collection drops "inner".
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/outer/inner/a.txt", .data = "beta" });
    store.used_bytes = 0;
    store.quota = 2000;
    index.rescanAll();
    store.quota = null;
    try testing.expect(!std.mem.eql(u8, &root, &index.shares.items[0].root.?));
    const Block = struct {
        fn drop(t: anytype) !void {
            var dir = try t.dir.openDir(testing.io, "blocks", .{ .iterate = true });
            defer dir.close(testing.io);
            var it = dir.iterate();
            while (try it.next(testing.io)) |e| if (e.name.len == 64) try dir.deleteFile(testing.io, e.name);
        }
    };
    try Block.drop(tmp);
    // With room again, all of it is back: the published tree is whole.
    index.rescanAll();
    for ([_][]const u8{ outer, inner }) |path| {
        var name: [80]u8 = undefined;
        const hex = std.fmt.bytesToHex(dirCid(index, path).?, .lower);
        try tmp.dir.access(io, try std.fmt.bufPrint(&name, "blocks/{s}", .{hex}), .{});
    }
}

test "shares: a big file of a scan that failed is whole again after a collection" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");
    var big: [3 << 20]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&big);
    // Left out with its folder, or seen by a scan that could not store its root.
    for ([_]bool{ true, false }) |only_folder| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "docs/outer");
        try tmp.dir.createDirPath(io, "blocks");
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
        const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
        defer allocator.free(blocks);
        const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
        defer allocator.free(docs);
        var store = try storage.engine.StorageEngine.init(allocator, blocks);
        defer store.deinit();
        const index = try ShareIndex.create(allocator, io, &store);
        defer index.destroy();
        try index.add("docs", docs);
        for (0..200) |i| {
            var name: [40]u8 = undefined;
            const where = if (only_folder) "docs/outer" else "docs";
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}/{d}", .{ where, i }), .data = "x" });
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "docs/outer/big.bin", .data = &big });
        // Room for the file's own parent, not for the folder of 200 files.
        store.used_bytes = 0;
        store.quota = 6000;
        index.rescanAll();
        store.quota = null;
        try testing.expect(index.scanner.files_hashed > 200);
        // The collection: what no published tree holds goes.
        var dir = try tmp.dir.openDir(io, "blocks", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.name.len == 64) try dir.deleteFile(io, e.name);

        index.rescanAll();
        const loader = tree.Loader.local(&store);
        const outer = try tree.resolve(allocator, loader, index.shares.items[0].root.?, "outer/big.bin");
        const out = try allocator.alloc(u8, big.len);
        defer allocator.free(out);
        try testing.expectEqual(big.len, try tree.readAt(allocator, loader, outer.cid, 0, out));
        try testing.expectEqualSlices(u8, &big, out);
    }
}

test "shares: a new folder that could not be stored is stored by the next scan" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/a.txt", .data = "alpha" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    // Full: neither the new folder nor the root can be stored, so the old
    // root stays published, one scan behind.
    try tmp.dir.createDirPath(io, "docs/new");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/new/b.txt", .data = "beta" });
    store.used_bytes = 0;
    store.quota = 1;
    index.rescanAll();
    store.quota = null;
    index.rescanAll();
    const new = try std.fs.path.join(allocator, &.{ docs, "new" });
    defer allocator.free(new);
    var name: [80]u8 = undefined;
    const hex = std.fmt.bytesToHex(dirCid(index, new).?, .lower);
    try tmp.dir.access(io, try std.fmt.bufPrint(&name, "blocks/{s}", .{hex}), .{});
}

test "shares: hashing changed files does not lengthen the pause" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    {
        var big = try tmp.dir.createFile(io, "docs/big.bin", .{});
        defer big.close(io);
        try big.setLength(io, 256 << 20);
    }
    const look_ms = index.rescanOne("docs");
    try testing.expectEqual(@as(u64, 1), index.scanner.files_hashed);
    try testing.expect(index.scanner.hash_ms > 50 and look_ms * 5 < index.scanner.hash_ms);
}

test "shares: stop ends a scan under way, and the next one goes on from there" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/a.txt", .data = "alpha" });
    {
        // Sparse: hashing it takes far longer than this test waits.
        var big = try tmp.dir.createFile(io, "docs/big.bin", .{});
        defer big.close(io);
        try big.setLength(io, 64 << 30);
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    {
        const index = try ShareIndex.create(allocator, io, &store);
        defer index.destroy();
        try index.register("docs", docs);
        try index.start();
        sync.sleep(300 * std.time.ns_per_ms);
        const began = sync.monotonicMillis();
        index.stop();
        try testing.expect(sync.monotonicMillis() - began < 2000);
        try testing.expect(index.shares.items[0].scan_error == null);
    }
    try tmp.dir.deleteFile(io, "docs/big.bin");
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    try testing.expectEqual(@as(u64, 1), index.shares.items[0].files);
}

test "shares: listing follows add, rescan and remove" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/a.txt", .data = "alpha" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();

    try testing.expectError(error.InvalidShareName, index.add("../x", docs));
    const initial_generation = index.generation;
    try index.add("docs", docs);
    const added_generation = index.generation;
    try testing.expect(added_generation != initial_generation);
    index.rescanAll();
    try testing.expectEqual(added_generation, index.generation);

    const bytes = try index.listing(allocator);
    defer allocator.free(bytes);
    const listed = try tree.decodeListing(allocator, bytes);
    defer listed.deinit();
    try testing.expectEqual(@as(usize, 1), listed.entries.len);
    try testing.expectEqualStrings("docs", listed.entries[0].name);
    try testing.expectEqual(@as(u64, 5), listed.entries[0].size);

    const loader = tree.Loader.local(&store);
    const file = try tree.resolve(allocator, loader, listed.entries[0].cid, "a.txt");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("alpha", buf[0..try tree.readAt(allocator, loader, file.cid, 0, &buf)]);

    try tmp.dir.writeFile(io, .{ .sub_path = "docs/b.txt", .data = "beta!" });
    const Probe = struct {
        index: *ShareIndex,
        called: bool = false,
        collection_started: bool = false,
        scan_started_s: ?i64 = null,

        fn report(ctx: *anyopaque, _: scan.Result) !void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            probe.called = true;
            probe.index.mutex.lock();
            probe.scan_started_s = probe.index.scan_started_s;
            probe.index.mutex.unlock();
            if (probe.index.store.tryBeginCollect()) {
                probe.collection_started = true;
                probe.index.store.endCollect();
            }
        }
    };
    var probe: Probe = .{ .index = index };
    index.scanner.progress = .{ .ctx = &probe, .reportFn = Probe.report, .first_ns = 0, .interval_ns = 0 };
    const before_scan_s = sync.timestamp();
    index.rescanAll();
    try testing.expect(probe.called and probe.collection_started);
    try testing.expect(probe.scan_started_s.? >= before_scan_s);
    try testing.expect(probe.scan_started_s.? <= sync.timestamp());
    try testing.expectEqual(null, index.scan_started_s);
    // A new root alone leaves the share set's generation.
    try testing.expectEqual(added_generation, index.generation);
    try testing.expect(store.tryBeginCollect());
    store.endCollect();
    const snap = try index.snapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, snap);
    try testing.expectEqual(@as(u64, 2), snap[0].files);
    try testing.expect(!std.mem.eql(u8, &snap[0].root.?, &listed.entries[0].cid));

    try testing.expect(index.remove("docs"));
    try testing.expect(index.generation != added_generation);
    const empty = try index.listing(allocator);
    defer allocator.free(empty);
    const none = try tree.decodeListing(allocator, empty);
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.entries.len);
}

test "shares: incremental rescans reuse, replace and retire leaves" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "media");
    try tmp.dir.createDirPath(io, "blocks");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const media = try std.fs.path.join(allocator, &.{ base, "media" });
    defer allocator.free(media);

    const params = storage.dag.builder.chunk_params;
    const sample = try allocator.alloc(u8, 1 + params.max_size + 5);
    defer allocator.free(sample);
    sample[0] = @intFromEnum(codec.Tag.leaf);
    var prng = std.Random.DefaultPrng.init(17);
    prng.random().bytes(sample[1..]);
    const cut = storage.chunker.cut(params, sample[1..]);
    const shared = storage.block.Block.new(sample[0 .. 1 + cut]).cid;
    const tail = sample[1 + cut ..][0..5];
    @memcpy(tail, "alpha");
    try tmp.dir.writeFile(io, .{ .sub_path = "media/a.bin", .data = sample[1 .. 1 + cut + tail.len] });
    @memcpy(tail, "beta!");
    try tmp.dir.writeFile(io, .{ .sub_path = "media/b.bin", .data = sample[1 .. 1 + cut + tail.len] });
    const alpha = storage.block.Block.new("\x00alpha").cid;
    const beta = storage.block.Block.new("\x00beta!").cid;
    const changed = storage.block.Block.new("\x00changed").cid;

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("media", media);

    try expectSharedLeaf(&index.files, &alpha, "alpha");
    try expectSharedLeaf(&index.files, &beta, "beta!");
    try expectSharedLeaf(&index.files, &shared, sample[1 .. 1 + cut]);
    const table = index.files.tables.items[0];
    const revision = index.files.guard.revision;
    // The one both have counts for each.
    try testing.expectEqual(@as(u32, 4), table.index.chunkCount());
    index.rescanAll();
    try testing.expectEqual(revision, index.files.guard.revision);
    try testing.expectEqual(@as(u64, 2), index.scanner.files_hashed);

    try tmp.dir.writeFile(io, .{ .sub_path = "media/a.bin", .data = "changed" });
    try expectSharedLeaf(&index.files, &shared, sample[1 .. 1 + cut]);
    index.rescanAll();
    try expectSharedLeaf(&index.files, &changed, "changed");
    try testing.expect(!index.files.has(&alpha));
    try expectSharedLeaf(&index.files, &shared, sample[1 .. 1 + cut]);

    try tmp.dir.writeFile(io, .{ .sub_path = "media/c.bin", .data = sample[1 .. 1 + cut] });
    index.rescanAll();
    try tmp.dir.deleteFile(io, "media/b.bin");
    try expectSharedLeaf(&index.files, &shared, sample[1 .. 1 + cut]);
    index.rescanAll();
    try testing.expect(!index.files.has(&beta));
    try expectSharedLeaf(&index.files, &shared, sample[1 .. 1 + cut]);
    try testing.expectEqual(@as(u32, 2), table.index.chunkCount());
    try testing.expectEqual(@as(u32, 0), table.index.groups.live);

    try testing.expect(index.remove("media"));
    try testing.expectEqual(@as(usize, 0), index.files.tables.items.len);
    try testing.expect(!index.files.has(&shared));
    try testing.expect(!index.files.has(&changed));
}

fn expectSharedLeaf(files: *filestore.Filestore, cid: *const codec.Cid, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const block = (try files.get(cid, allocator)) orelse return error.MissingSharedLeaf;
    defer allocator.free(block);
    try std.testing.expectEqual(@intFromEnum(codec.Tag.leaf), block[0]);
    try std.testing.expectEqualSlices(u8, expected, block[1..]);
}

test "shares: collectionCutoff spares rescans that publish after the snapshot" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/a.txt", .data = "alpha" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);

    const now_s: i64 = 100_000;
    const first = try index.collectionSnapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, first.shares);
    // Nothing scanning or published: only the slack.
    try testing.expectEqual(@as(?i64, now_s - ShareIndex.cutoff_slack_s), index.collectionCutoff(first, now_s));

    // A long rescan (it started at 1000) publishes a new root after the snapshot.
    const LongScan = struct {
        fn report(ctx: *anyopaque, _: scan.Result) !void {
            const idx: *ShareIndex = @ptrCast(@alignCast(ctx));
            idx.mutex.lock();
            defer idx.mutex.unlock();
            idx.scan_started_s = 1000;
        }
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/b.txt", .data = "beta!" });
    index.scanner.progress = .{ .ctx = index, .reportFn = LongScan.report, .first_ns = 0, .interval_ns = 0 };
    index.rescanAll();
    try testing.expectEqual(null, index.scan_started_s);
    // Not skipped: pinned to the scan's start.
    try testing.expectEqual(@as(?i64, 1000 - ShareIndex.cutoff_slack_s), index.collectionCutoff(first, now_s));

    // A later snapshot has that root: only the slack again; the older snapshot is spent.
    const second = try index.collectionSnapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, second.shares);
    try testing.expectEqual(@as(?i64, now_s - ShareIndex.cutoff_slack_s), index.collectionCutoff(second, now_s));
    try testing.expectEqual(null, index.collectionCutoff(first, now_s));

    // A share added, moved or removed still skips.
    try index.register("docs", blocks);
    try testing.expectEqual(null, index.collectionCutoff(second, now_s));
    const third = try index.collectionSnapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, third.shares);
    try testing.expect(index.remove("docs"));
    try testing.expectEqual(null, index.collectionCutoff(third, now_s));
}

test "shares: a first scan lists its progress, and every file reads back" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "media/a");
    try tmp.dir.createDirPath(io, "media/b");
    try tmp.dir.createDirPath(io, "blocks");
    var big: [3 << 20]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&big);
    try tmp.dir.writeFile(io, .{ .sub_path = "media/a/one.txt", .data = "first" });
    try tmp.dir.writeFile(io, .{ .sub_path = "media/a/two.txt", .data = "second" });
    try tmp.dir.writeFile(io, .{ .sub_path = "media/b/big.bin", .data = &big });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const media = try std.fs.path.join(allocator, &.{ base, "media" });
    defer allocator.free(media);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    // Report after every file.
    index.progress_first_ns = 0;
    index.progress_interval_ns = 0;
    try index.add("media", media);

    // Reports and the final root all use the same table.
    try testing.expectEqual(@as(usize, 1), index.files.tables.items.len);
    const snap = try index.snapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, snap);
    try testing.expectEqual(@as(u64, 3), snap[0].files);
    try testing.expect(!snap[0].indexing);

    const loader = tree.Loader.local(&store);
    const file = try tree.resolve(allocator, loader, snap[0].root.?, "b/big.bin");
    const out = try allocator.alloc(u8, big.len);
    defer allocator.free(out);
    try testing.expectEqual(big.len, try tree.readAt(allocator, loader, file.cid, 0, out));
    try testing.expectEqualSlices(u8, &big, out);
}

test "shares: a restart reuses the scan cache instead of re-reading files" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    var big: [3 << 20]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(11);
    prng.random().bytes(&big);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/small.txt", .data = "tiny" });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/big.bin", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/gone.txt", .data = "bye" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    var first_root: codec.Cid = undefined;
    {
        const index = try ShareIndex.create(allocator, io, &store);
        defer index.destroy();
        try index.add("docs", docs);
        try testing.expectEqual(@as(u64, 3), index.scanner.files_hashed);
        // Deleted between runs: forgotten by the next scan.
        try tmp.dir.deleteFile(io, "docs/gone.txt");
        try index.add("docs", docs);
        const snap = try index.snapshot(allocator);
        defer ShareIndex.freeSnapshot(allocator, snap);
        first_root = snap[0].root.?;
    }

    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    // Loaded by the first scan, not at the node's start.
    try testing.expectEqual(@as(usize, 0), index.files.tables.items.len);
    try index.add("docs", docs);
    try testing.expectEqual(@as(u32, 2), index.files.tables.items[0].index.files.live);
    try testing.expectEqual(@as(u64, 0), index.scanner.files_hashed);
    const snap = try index.snapshot(allocator);
    defer ShareIndex.freeSnapshot(allocator, snap);
    try testing.expectEqualSlices(u8, &first_root, &snap[0].root.?);

    // The leaves rebuilt from the store serve the bytes.
    const loader = tree.Loader.local(&store);
    const file = try tree.resolve(allocator, loader, snap[0].root.?, "big.bin");
    const out = try allocator.alloc(u8, big.len);
    defer allocator.free(out);
    try testing.expectEqual(big.len, try tree.readAt(allocator, loader, file.cid, 0, out));
    try testing.expectEqualSlices(u8, &big, out);
    const small = try tree.resolve(allocator, loader, snap[0].root.?, "small.txt");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("tiny", buf[0..try tree.readAt(allocator, loader, small.cid, 0, &buf)]);
}

test "shares: a share not scanned yet is listed empty, as indexing" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "movies");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "movies/a.mkv", .data = "film" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const movies = try std.fs.path.join(allocator, &.{ base, "movies" });
    defer allocator.free(movies);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.register("Movies", movies);

    const before = try index.listing(allocator);
    defer allocator.free(before);
    const pending = try tree.decodeListing(allocator, before);
    defer pending.deinit();
    const e = pending.find("Movies").?;
    try testing.expectEqual(@as(u64, 0), e.mtime);
    try testing.expectEqual(@as(u64, 0), e.size);
    const inside = try tree.listDir(allocator, tree.Loader.local(&store), &e.cid);
    defer inside.deinit();
    try testing.expectEqual(@as(usize, 0), inside.entries.len);

    index.rescanAll();
    const after = try index.listing(allocator);
    defer allocator.free(after);
    const scanned = try tree.decodeListing(allocator, after);
    defer scanned.deinit();
    try testing.expect(scanned.find("Movies").?.mtime > 0);
    try testing.expectEqual(@as(u64, 4), scanned.find("Movies").?.size);
}

test "shares: re-add mid-scan does not install stale result" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "old_folder");
    try tmp.dir.createDirPath(io, "new_folder");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "old_folder/old.txt", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "new_folder/new.txt", .data = "new" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const old_path = try std.fs.path.join(allocator, &.{ base, "old_folder" });
    defer allocator.free(old_path);
    const new_path = try std.fs.path.join(allocator, &.{ base, "new_folder" });
    defer allocator.free(new_path);

    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();

    try index.add("test_share", old_path);
    const gen0 = index.shares.items[0].generation;
    const old = storage.block.Block.new("\x00old").cid;
    const new = storage.block.Block.new("\x00new").cid;
    try expectSharedLeaf(&index.files, &old, "old");

    const Move = struct {
        index: *ShareIndex,
        path: []const u8,
        done: bool = false,

        fn report(ctx: *anyopaque, _: scan.Result) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.done) return;
            try self.index.register("test_share", self.path);
            self.done = true;
        }
    };
    var move: Move = .{ .index = index, .path = new_path };
    index.scanner.progress = .{ .ctx = &move, .reportFn = Move.report, .first_ns = 0, .interval_ns = 0 };
    index.rescanAll();
    try testing.expect(move.done);

    const gen1 = index.shares.items[0].generation;
    try testing.expect(gen1 != gen0);
    try testing.expectEqualStrings(new_path, index.shares.items[0].path);
    try testing.expectEqual(null, index.shares.items[0].root);
    try testing.expectEqual(@as(usize, 0), index.files.tables.items.len);
    try testing.expect(!index.files.has(&old));

    index.rescanAll();
    try expectSharedLeaf(&index.files, &new, "new");
    try testing.expect(!index.files.has(&old));
}

test "shares: a folder shared twice, or inside another, is read once" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs/in/deep");
    try tmp.dir.createDirPath(io, "blocks");
    var big: [3 << 20]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(19);
    prng.random().bytes(&big);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/in/deep/big.bin", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/in/small.txt", .data = "small" });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/empty.txt", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    const in = try std.fs.path.join(allocator, &.{ docs, "in" });
    defer allocator.free(in);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const small = storage.block.Block.new("\x00small").cid;
    {
        const index = try ShareIndex.create(allocator, io, &store);
        defer index.destroy();
        try index.add("docs", docs);
        try testing.expectEqual(@as(u64, 3), index.scanner.files_hashed);
        try index.add("in", in);
        try index.add("again", docs);
        try testing.expectEqual(@as(u64, 3), index.scanner.files_hashed);
        // The last one that has it serves it, and takes over the scan cache:
        // what changes from now on is known after a restart.
        try testing.expect(index.remove("docs") and index.remove("in"));
        try tmp.dir.writeFile(io, .{ .sub_path = "docs/later.txt", .data = "later" });
        index.rescanAll();
        try testing.expectEqual(@as(u64, 4), index.scanner.files_hashed);
        try expectSharedLeaf(&index.files, &small, "small");
        const roots = index.shares.items[0].root.?;
        const tree = @import("tree.zig");
        const loader = tree.Loader.local(&store);
        const file = try tree.resolve(allocator, loader, roots, "in/deep/big.bin");
        const out = try allocator.alloc(u8, big.len);
        defer allocator.free(out);
        try testing.expectEqual(big.len, try tree.readAt(allocator, loader, file.cid, 0, out));
        try testing.expectEqualSlices(u8, &big, out);
        try testing.expect(index.remove("again"));
        try testing.expect(!index.files.has(&small));
        // Shared anew under another name: the scan cache is still there.
        try index.add("renamed", docs);
        try testing.expectEqual(@as(u64, 4), index.scanner.files_hashed);
    }
}

test "shares: a share's index is freed when it is removed, also in the middle of a scan" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    for (0..50) |i| {
        var name: [20]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "docs/{d}", .{i}), .data = "x" });
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    const Remove = struct {
        fn report(ctx: *anyopaque, _: scan.Result) !void {
            const ix: *ShareIndex = @ptrCast(@alignCast(ctx));
            _ = ix.remove("docs");
        }
    };
    try index.add("docs", docs);
    index.scanner.progress = .{ .ctx = index, .reportFn = Remove.report, .first_ns = 0, .interval_ns = 0 };
    index.rescanAll(); // the testing allocator tells of anything kept or freed twice
    try testing.expectEqual(@as(usize, 0), index.files.tables.items.len);
    try testing.expectEqual(@as(usize, 0), index.shares.items.len);
}

test "shares: what a collection took while a folder was not shared is stored again" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    // Several chunks, yet no bigger than one can be.
    var medium: [900 << 10]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(23);
    prng.random().bytes(&medium);
    try testing.expect(storage.chunker.cut(storage.dag.builder.chunk_params, &medium) < medium.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/medium.bin", .data = &medium });
    // One chunk, though big enough for several.
    const zeros: [200 << 10]u8 = @splat(0);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/whole.bin", .data = &zeros });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/empty", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    const whole = index.files.tables.items[0].index;
    try testing.expectEqual(@as(u32, zeros.len), whole.wholeLen(whole.findFile(0, "whole.bin").?));
    try testing.expect(index.remove("docs"));
    var dir = try tmp.dir.openDir(io, "blocks", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| if (e.name.len == 64) try dir.deleteFile(io, e.name);

    try index.add("docs", docs);
    // The first three times, then the two that needed a stored block.
    try testing.expectEqual(@as(u64, 5), index.scanner.files_hashed);
    const loader = tree.Loader.local(&store);
    const root = index.shares.items[0].root.?;
    const out = try allocator.alloc(u8, medium.len + 1);
    defer allocator.free(out);
    for ([_][]const u8{ "medium.bin", "whole.bin", "empty" }, [_][]const u8{ &medium, &zeros, "" }) |name, want| {
        const file = try tree.resolve(allocator, loader, root, name);
        try testing.expect(store.has(&file.cid));
        try testing.expectEqualSlices(u8, want, out[0..try tree.readAt(allocator, loader, file.cid, 0, out)]);
    }
}

test "shares: files of a first or later scan that failed read back after a collection" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");
    // Several chunks: more than one can hold, and not.
    const data = try allocator.alloc(u8, 3 << 20);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(data);
    for ([_]usize{ data.len, 600 << 10 }) |len| for ([_]bool{ true, false }) |first| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "docs");
        try tmp.dir.createDirPath(io, "blocks");
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
        const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
        defer allocator.free(blocks);
        const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
        defer allocator.free(docs);
        var store = try storage.engine.StorageEngine.init(allocator, blocks);
        defer store.deinit();
        const index = try ShareIndex.create(allocator, io, &store);
        defer index.destroy();
        try index.register("docs", docs);
        if (!first) index.rescanAll();
        try tmp.dir.writeFile(io, .{ .sub_path = "docs/big.bin", .data = data[0..len] });
        for (0..200) |i| {
            var name: [20]u8 = undefined;
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "docs/{d}", .{i}), .data = "x" });
        }
        // Room for the file's parent, not for the folder: the scan fails.
        store.used_bytes = 0;
        store.quota = 4000;
        index.rescanAll();
        store.quota = null;
        try testing.expect(index.shares.items[0].scan_error != null);
        var dir = try tmp.dir.openDir(io, "blocks", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.name.len == 64) try dir.deleteFile(io, e.name);

        index.rescanAll();
        const loader = tree.Loader.local(&store);
        const file = try tree.resolve(allocator, loader, index.shares.items[0].root.?, "big.bin");
        const out = try allocator.alloc(u8, len);
        defer allocator.free(out);
        try testing.expectEqual(len, try tree.readAt(allocator, loader, file.cid, 0, out));
        try testing.expectEqualSlices(u8, data[0..len], out);
    };
}

test "shares: a file so big that its last parents have one link each reads after a restart" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var store = try storage.engine.StorageEngine.init(allocator, base);
    defer store.deinit();
    // Its parents, as DagBuilder makes them for 174 * 174 + 1 chunks.
    const fan = 174;
    const leaf_size = 100 << 10;
    var layer: std.ArrayList(storage.dag.DagLink) = .empty;
    defer layer.deinit(allocator);
    var cids: std.heap.ArenaAllocator = .init(allocator);
    defer cids.deinit();
    for (0..fan * fan + 1) |i| {
        const cid = try cids.allocator().create(codec.Cid);
        cid.* = @splat(9);
        std.mem.writeInt(u64, cid[0..8], i, .little);
        try layer.append(allocator, .{ .name = "", .cid = cid, .size = leaf_size });
    }
    while (layer.items.len > 1) {
        var above: std.ArrayList(storage.dag.DagLink) = .empty;
        var i: usize = 0;
        while (i < layer.items.len) : (i += fan) {
            const links = layer.items[i..@min(i + fan, layer.items.len)];
            var size: u64 = 0;
            for (links) |l| size += l.size;
            const bytes = try codec.encodeParent(allocator, links);
            defer allocator.free(bytes);
            const block = storage.block.Block.new(bytes);
            try store.put(block);
            const cid = try cids.allocator().create(codec.Cid);
            cid.* = block.cid;
            try above.append(allocator, .{ .name = "", .cid = cid, .size = size });
        }
        layer.deinit(allocator);
        layer = above;
    }
    var scanner = scan.Scanner.init(allocator, io, &store);
    defer scanner.deinit();
    const leaves = (try scanner.keepParents(layer.items[0].cid[0..32], (fan * fan + 1) * leaf_size)).?;
    defer allocator.free(leaves);
    try testing.expectEqual(@as(usize, fan * fan + 1), leaves.len);
    for (leaves, 0..) |l, i| {
        try testing.expectEqual(@as(u64, i), std.mem.readInt(u64, l.cid[0..8], .little));
        try testing.expectEqual(@as(u64, i) * leaf_size, l.offset);
    }
}

test "shares: a collection that is deleting already spares what a folder shared again uses" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.createDirPath(io, "blocks");
    var big: [3 << 20]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(5);
    prng.random().bytes(&big);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/big.bin", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/empty", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const docs = try std.fs.path.join(allocator, &.{ base, "docs" });
    defer allocator.free(docs);
    var store = try storage.engine.StorageEngine.init(allocator, blocks);
    defer store.deinit();
    const index = try ShareIndex.create(allocator, io, &store);
    defer index.destroy();
    try index.add("docs", docs);
    try testing.expect(index.remove("docs"));
    const Old = struct {
        fn make(s: *storage.engine.StorageEngine) !usize {
            var n: usize = 0;
            var it = s.root_dir.iterate();
            while (try it.next(testing.io)) |e| if (e.name.len == 64) {
                try s.root_dir.setTimestamps(testing.io, e.name, .{ .modify_timestamp = .{ .new = .fromNanoseconds(std.time.ns_per_s) } });
                n += 1;
            };
            return n;
        }
    };
    try testing.expect(try Old.make(&store) > 0);
    // It decided what to delete, by age, before the folder came back.
    const cutoff_s = sync.timestamp() - 1000;
    try index.add("docs", docs);
    try testing.expectEqual(@as(u64, 2), index.scanner.files_hashed);
    var it = store.root_dir.iterate();
    while (try it.next(io)) |e| if (e.name.len == 64) {
        const stat = try store.root_dir.statFile(io, e.name, .{});
        try testing.expect(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s) > cutoff_s);
    };
    // And a rescan that changes nothing leaves them alone.
    _ = try Old.make(&store);
    index.rescanAll();
    it = store.root_dir.iterate();
    while (try it.next(io)) |e| if (e.name.len == 64) {
        const stat = try store.root_dir.statFile(io, e.name, .{});
        try testing.expectEqual(@as(i96, std.time.ns_per_s), stat.mtime.nanoseconds);
    };
}
