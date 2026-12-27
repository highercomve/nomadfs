//! Turns a local folder into a Merkle tree: every regular file becomes a
//! file DAG (DagBuilder) and every directory a dir block (codec.encodeDir)
//! listing its children by name. The folder's root CID changes whenever
//! anything under it changes, and unchanged files reuse their blocks.
//!
//! With a filestore target set, file bytes are not copied: leaves are
//! recorded as (file, offset, length) and served from the files themselves
//! (filestore.zig); only dir and parent blocks enter the store.
//!
//! Files whose size and mtime match the previous scan are not re-read: the
//! scanner remembers their CIDs, across restarts too
//! with a scan cache (scan_cache.zig). Symlinks, devices, sockets, names a peer
//! could not map onto its own filesystem, and entries that cannot be read
//! are skipped rather than failing the whole share.
//!
//! A first scan of a large folder takes long, so it can report progress: a
//! root of everything scanned so far, every `Progress.interval_ns``.

const std = @import("std");
const storage = @import("../storage/mod.zig");
const sync = @import("../sync.zig");
const codec = storage.dag.codec;
const StorageEngine = storage.engine.StorageEngine;
const Block = storage.block.Block;
const filestore = @import("filestore.zig");
const ScanCache = @import("scan_cache.zig").ScanCache;

pub const Cid = codec.Cid;

/// Directory nesting a scan follows. Deeper subtrees are skipped.
pub const max_depth = 32;

pub const Result = struct {
    root: Cid,
    /// Sum of file sizes under the folder.
    size: u64,
    files: u64,
};

const Remembered = struct {
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,
    inode: u64,
    cid: Cid,
    /// The scan that last saw the file (pruning).
    generation: u32 = 0,
};

/// The scan that last saw a folder stamps it last, after everything in it:
/// what has the root's stamp was in the root's scan, which was finished.
const RememberedDir = struct { cid: Cid, generation: u32 };

/// Called during a long scan with a root of what has been scanned so far
/// (partial directories included). An error aborts the scan.
pub const Progress = struct {
    ctx: *anyopaque,
    reportFn: *const fn (ctx: *anyopaque, partial: Result) anyerror!void,
    /// The first report comes after `first_ns`, then every `interval_ns`.
    first_ns: u64 = 1 * std.time.ns_per_s,
    interval_ns: u64 = 10 * std.time.ns_per_s,
};

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *StorageEngine,
    /// Absolute file path -> what the last scan built from it.
    remembered: std.StringHashMapUnmanaged(Remembered) = .empty,
    /// When set, leaves are indexed in the share instead of stored as
    /// blocks. Dir and parent blocks are stored either way.
    target: ?filestore.Filestore.Target = null,
    /// The chunking buffers, reused for every file (allocated on first use).
    scratch: ?storage.dag.DagBuilder.Scratch = null,
    /// What `remembered` is saved to (loadCache).
    cache: ?ScanCache = null,
    /// Absolute folder path -> its dir block. Unlike `remembered`, not saved.
    dirs: std.StringHashMapUnmanaged(RememberedDir) = .empty,
    /// Set for the next scan only (scan clears it): the root of the last
    /// scan that is still served, so no collection drops its blocks. The dir
    /// blocks that are the same as in it are not written again.
    published: ?Cid = null,
    /// `dirs` entries of this generation are part of `published`.
    published_generation: ?u32 = null,
    /// While this says true, a scan ends soon with error.ScanCancelled,
    /// even in the middle of a file. What it hashed so far is remembered.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// The scan in progress, for `Remembered.generation`.
    generation: u32 = 0,
    /// Set for the next scan only (scan clears it).
    progress: ?Progress = null,
    /// The directories being scanned, outermost first (progress reports).
    frames: std.ArrayList(Frame) = .empty,
    next_report_ns: i96 = 0,
    files_seen: u64 = 0,
    /// Files read and hashed (not reused), since init.
    files_hashed: u64 = 0,
    /// How long reading and hashing them took, since init.
    hash_ms: u64 = 0,

    const Frame = struct {
        name: []const u8,
        entries: *std.ArrayList(codec.DirEntry),
        total: *const u64,
        /// The folder's subfolders, in scan order; those from `next_dir`
        /// on aren't reached yet (the one before it is being scanned).
        dirs: []const []const u8,
        next_dir: *const usize,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *StorageEngine) Scanner {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    /// Loads the scan cache kept in the store's directory, and saves to it
    /// from then on. Without it every start re-reads every shared file.
    pub fn loadCache(self: *Scanner) !void {
        if (self.cache != null) return;
        self.cache = try ScanCache.open(self.allocator, self.io, self.store.root_dir, self);
        std.debug.print("share: scan cache has {d} files\n", .{self.remembered.count()});
    }

    /// ScanCache.open visitor: an entry from disk.
    pub fn put(self: *Scanner, path: []const u8, e: @import("scan_cache.zig").Entry) !void {
        try self.checkCancelled();
        const gop = try self.remembered.getOrPut(self.allocator, path);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                self.remembered.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = .{ .size = e.size, .mtime_ns = e.mtime_ns, .ctime_ns = e.ctime_ns, .inode = e.inode, .cid = e.cid };
    }

    /// ScanCache.open visitor: a forgotten entry.
    pub fn drop(self: *Scanner, path: []const u8) !void {
        const kv = self.remembered.fetchRemove(path) orelse return;
        self.allocator.free(kv.key);
    }

    pub fn deinit(self: *Scanner) void {
        if (self.cache) |*c| c.close();
        self.frames.deinit(self.allocator);
        if (self.scratch) |*sc| sc.deinit(self.allocator);
        var it = self.remembered.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
        }
        self.remembered.deinit(self.allocator);
        var dirs = self.dirs.keyIterator();
        while (dirs.next()) |path| self.allocator.free(path.*);
        self.dirs.deinit(self.allocator);
    }

    /// Builds the tree for the folder at `path` (absolute or cwd-relative).
    pub fn scan(self: *Scanner, path: []const u8) !Result {
        defer self.progress = null;
        defer self.frames.clearRetainingCapacity();
        defer if (self.target) |target| target.sweep();
        // Why nothing with the root's stamp can have been collected: a scan
        // stamps a folder once its block is stored and its parent will list
        // it (one it leaves out is forgotten, forgetDirs), and the root last.
        // So all of them hang from that root, which `published` says is
        // still this share's, and a collection keeps what a share's root
        // reaches. `published` must never be any other root.
        self.published_generation = null;
        if (self.published) |root| if (self.dirs.get(path)) |last| {
            if (std.mem.eql(u8, &last.cid, &root)) self.published_generation = last.generation;
        };
        self.published = null;
        self.generation +%= 1;
        self.files_seen = 0;
        if (self.progress) |p| self.next_report_ns = now(self.io) + p.first_ns;

        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var files: u64 = 0;
        const node = try self.scanDir(dir, "", path, 0, &files);
        if (self.target) |target| try target.forgetUnseen(self.generation);
        self.forgetUnseen(path);
        self.saveCache();
        return .{ .root = node.cid, .size = node.size, .files = files };
    }

    /// Drops what's remembered under `root` that this scan didn't see
    /// (deleted or moved files).
    fn forgetUnseen(self: *Scanner, root: []const u8) void {
        var dirs = self.dirs.iterator();
        while (dirs.next()) |e| {
            if (e.value_ptr.generation == self.generation or !isUnder(e.key_ptr.*, root)) continue;
            self.allocator.free(e.key_ptr.*);
            self.dirs.removeByPtr(e.key_ptr);
        }
        var it = self.remembered.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.generation == self.generation or !isUnder(e.key_ptr.*, root)) continue;
            if (self.cache) |*c| c.drop(e.key_ptr.*) catch {};
            self.allocator.free(e.key_ptr.*);
            self.remembered.removeByPtr(e.key_ptr);
        }
    }

    fn isUnder(path: []const u8, root: []const u8) bool {
        if (!std.mem.startsWith(u8, path, root)) return false;
        return root.len == 0 or std.fs.path.isSep(root[root.len - 1]) or
            (path.len > root.len and std.fs.path.isSep(path[root.len]));
    }

    /// Forgets the folder at `path` and what is in it: this scan left it out,
    /// so what it stored for them is part of no published tree, whatever
    /// their stamps say, and may be collected.
    fn forgetDirs(self: *Scanner, path: []const u8) void {
        // Files: as not seen by this scan (forgetUnseen drops them).
        var files = self.remembered.iterator();
        while (files.next()) |e| {
            if (isUnder(e.key_ptr.*, path)) e.value_ptr.generation = self.generation -% 1;
        }
        var dirs = self.dirs.iterator();
        while (dirs.next()) |e| {
            if (!std.mem.eql(u8, e.key_ptr.*, path) and !isUnder(e.key_ptr.*, path)) continue;
            self.allocator.free(e.key_ptr.*);
            self.dirs.removeByPtr(e.key_ptr);
        }
    }

    /// Stores the dir block of the folder at `path`, unless the published
    /// tree has the same one: a rescan of a big share that changed nothing
    /// then writes nothing.
    fn putDir(self: *Scanner, path: []const u8, block: Block) !void {
        const kept = if (self.dirs.get(path)) |dir|
            std.mem.eql(u8, &dir.cid, &block.cid) and self.published_generation == dir.generation
        else
            false;
        if (!kept) try self.store.put(block);
        // Only now that the store has it: a stamp stands for a block.
        const gop = try self.dirs.getOrPut(self.allocator, path);
        if (!gop.found_existing) gop.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
            self.dirs.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.value_ptr.* = .{ .cid = block.cid, .generation = self.generation };
    }

    fn saveCache(self: *Scanner) void {
        const cache = &(self.cache orelse return);
        cache.flush() catch |err| std.debug.print("share: saving the scan cache failed: {any}\n", .{err});
        if (cache.wantsCompaction(self.remembered.count())) {
            var it = CompactionIterator{ .inner = self.remembered.iterator() };
            cache.compact(&it) catch |err| std.debug.print("share: compacting the scan cache failed: {any}\n", .{err});
        }
    }

    const CompactionIterator = struct {
        inner: std.StringHashMapUnmanaged(Remembered).Iterator,

        pub fn next(self: *CompactionIterator) ?struct { path: []const u8, entry: @import("scan_cache.zig").Entry } {
            const e = self.inner.next() orelse return null;
            return .{ .path = e.key_ptr.*, .entry = cacheEntry(e.value_ptr.*) };
        }
    };

    /// Flushes what has been scanned so far as a consistent tree and calls
    /// `progress.reportFn`. Does nothing until `next_report_ns`.
    fn checkpoint(self: *Scanner) !void {
        const p = self.progress orelse return;
        const t = now(self.io);
        if (t < self.next_report_ns) return;
        self.next_report_ns = t + p.interval_ns;

        // Walk backwards up the stack: for each directory not finished yet,
        // encode a block with the entries done so far, the subfolder being
        // scanned (using the block just built for it), and empty dirs for
        // the subfolders not reached yet.
        var child: ?codec.DirEntry = null;
        var child_cid: Cid = undefined;
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const frame = self.frames.items[i];
            var entries: std.ArrayList(codec.DirEntry) = .empty;
            defer entries.deinit(self.allocator);
            try entries.appendSlice(self.allocator, frame.entries.items);
            if (child) |c| try entries.append(self.allocator, c);
            const empty = try self.emptyDirCid();
            for (frame.dirs[frame.next_dir.*..]) |dir_name| {
                try entries.append(self.allocator, .{ .name = dir_name, .cid = &empty, .size = 0, .kind = .dir, .mtime = 0 });
            }
            sortEntries(entries.items);
            const bytes = try codec.encodeDir(self.allocator, entries.items);
            defer self.allocator.free(bytes);
            const block = Block.new(bytes);
            try self.store.put(block);
            const size = frame.total.* + if (child) |c| c.size else 0;
            child_cid = block.cid;
            child = .{ .name = frame.name, .cid = &child_cid, .size = size, .kind = .dir, .mtime = 0 };
        }
        const root = child orelse return;
        self.saveCache();
        try p.reportFn(p.ctx, .{ .root = child_cid, .size = root.size, .files = self.files_seen });
    }

    const Node = struct { cid: Cid, size: u64 };

    fn scanDir(self: *Scanner, dir: std.Io.Dir, name: []const u8, path: []const u8, depth: u8, files: *u64) anyerror!Node {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The whole listing first: the files go before the subfolders (a
        // folder's own files show up before a deep subtree is done), and a
        // progress report can list the subfolders not reached yet.
        var file_names: std.ArrayList([]const u8) = .empty;
        var dir_names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            try self.checkCancelled();
            if (!codec.isValidName(entry.name)) continue;
            var kind = entry.kind;
            if (kind == .unknown) {
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch null;
                if (stat) |st| kind = st.kind;
            }
            switch (kind) {
                .file => try file_names.append(arena, try arena.dupe(u8, entry.name)),
                .directory => if (depth + 1 < max_depth) try dir_names.append(arena, try arena.dupe(u8, entry.name)),
                else => {},
            }
        }

        var entries: std.ArrayList(codec.DirEntry) = .empty;
        var total: u64 = 0;
        var next_dir: usize = 0;
        try self.frames.append(self.allocator, .{
            .name = name,
            .entries = &entries,
            .total = &total,
            .dirs = dir_names.items,
            .next_dir = &next_dir,
        });
        defer _ = self.frames.pop();

        for (file_names.items) |file_name| {
            try self.checkCancelled();
            const child_path = try std.fs.path.join(arena, &.{ path, file_name });
            const built = self.scanFile(dir, file_name, child_path) catch |err| {
                if (err == error.ScanCancelled) return err;
                std.debug.print("share: skipping {s}: {any}\n", .{ child_path, err });
                continue;
            };
            try entries.append(arena, .{
                .name = file_name,
                .cid = try arena.dupe(u8, &built.cid),
                .size = built.size,
                .kind = .file,
                .mtime = built.mtime,
            });
            total += built.size;
            files.* += 1;
            self.files_seen += 1;
            // A failed report is retried at the next one; only a
            // cancelled scan stops.
            self.checkpoint() catch |err| {
                if (err == error.ScanCancelled) return err;
                std.debug.print("share: progress report failed: {any}\n", .{err});
            };
        }

        for (dir_names.items, 0..) |dir_name, i| {
            try self.checkCancelled();
            next_dir = i + 1;
            const child_path = try std.fs.path.join(arena, &.{ path, dir_name });
            var sub = dir.openDir(self.io, dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                std.debug.print("share: skipping {s}: {any}\n", .{ child_path, err });
                continue;
            };
            defer sub.close(self.io);
            const mtime = mtimeSeconds((sub.stat(self.io) catch null));
            const child = self.scanDir(sub, dir_name, child_path, depth + 1, files) catch |err| switch (err) {
                error.ScanCancelled => return err,
                else => {
                    std.debug.print("share: skipping {s}: {any}\n", .{ child_path, err });
                    self.forgetDirs(child_path);
                    continue;
                },
            };
            try entries.append(arena, .{
                .name = dir_name,
                .cid = try arena.dupe(u8, &child.cid),
                .size = child.size,
                .kind = .dir,
                .mtime = mtime,
            });
            total += child.size;
        }

        try self.checkCancelled();
        sortEntries(entries.items);
        const bytes = try codec.encodeDir(self.allocator, entries.items);
        defer self.allocator.free(bytes);
        const block = Block.new(bytes);
        try self.putDir(path, block);
        return .{ .cid = block.cid, .size = total };
    }

    fn checkCancelled(self: *const Scanner) error{ScanCancelled}!void {
        if (self.cancel) |c| if (c.load(.acquire)) return error.ScanCancelled;
    }

    /// The file being hashed, until the scan is cancelled.
    const HashReader = struct {
        scanner: *const Scanner,
        inner: FileReader,

        pub fn read(self: *HashReader, dest: []u8) !usize {
            try self.scanner.checkCancelled();
            return self.inner.read(dest);
        }
    };

    const Built = struct { cid: Cid, size: u64, mtime: u64 };

    fn scanFile(self: *Scanner, dir: std.Io.Dir, name: []const u8, full_path: []const u8) !Built {
        const stat = try dir.statFile(self.io, name, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.NotRegularFile;
        if (self.remembered.getPtr(full_path)) |seen| {
            if (seen.size == stat.size and seen.mtime_ns == stat.mtime.nanoseconds and
                seen.ctime_ns == stat.ctime.nanoseconds and seen.inode == stat.inode)
            {
                if (try self.reuseFile(full_path, seen.*)) {
                    seen.generation = self.generation;
                    return .{ .cid = seen.cid, .size = seen.size, .mtime = mtimeSeconds(stat) };
                }
            }
        }

        var file = try filestore.openRegular(self.io, dir, name);
        defer file.close(self.io);
        return self.hashFile(file, try file.stat(self.io), full_path);
    }

    fn reuseFile(self: *Scanner, path: []const u8, seen: Remembered) !bool {
        const target = self.target orelse return true;
        // Its parent blocks are safe if it is in the published tree (see
        // published_generation). Seen by a scan that failed later, they hang
        // from nothing: still there, they are kept from now on; if not, the
        // file is read again.
        if (self.published_generation) |published| {
            if (seen.generation != published and !try self.refreshParents(&seen.cid, seen.size)) return false;
        }
        if (try target.reuseFile(path, seen.cid, self.generation)) return true;
        // A new table can reuse the parent blocks kept on disk.
        const leaves = if (seen.size == 0) &.{} else (self.leavesFromStore(seen.cid, seen.size) catch null) orelse return false;
        defer self.allocator.free(leaves);
        try target.setFile(path, seen.cid, self.generation, leaves);
        return true;
    }

    /// Refreshes the parent blocks of the file DAG at `root` (its leaves are
    /// the file itself); false when one is missing.
    fn refreshParents(self: *Scanner, root: *const Cid, size: u64) !bool {
        // First, so that none can go between looking and refreshing.
        if (!self.store.refresh(root)) return size <= storage.dag.builder.chunk_params.max_size; // one leaf
        const bytes = switch (try self.store.getLocalNode(root, self.allocator)) {
            .missing => return false,
            .leaf => return true,
            .node => |bytes| bytes,
        };
        defer self.allocator.free(bytes);
        var links = switch (codec.decode(bytes) catch return false) {
            .parent => |links| links,
            else => return false,
        };
        // Too big for a leaf: a parent, which must be here.
        while (links.next()) |link| if (!try self.refreshParents(link.cid, link.size)) return false;
        return true;
    }

    fn hashFile(self: *Scanner, file: std.Io.File, stat: std.Io.File.Stat, full_path: []const u8) !Built {
        const started = sync.monotonicMillis();
        defer self.hash_ms += @intCast(@max(0, sync.monotonicMillis() - started));
        var leaves: std.ArrayList(filestore.Leaf) = .empty;
        defer leaves.deinit(self.allocator);
        var collector = LeafCollector{ .allocator = self.allocator, .leaves = &leaves };

        if (self.scratch == null) self.scratch = try storage.dag.DagBuilder.Scratch.init(self.allocator);
        var builder = storage.dag.DagBuilder{
            .allocator = self.allocator,
            .store = self.store,
            .layout = .Balanced,
            .leaf_sink = if (self.target != null) collector.sink() else null,
            .scratch = &self.scratch.?,
        };
        var reader = HashReader{ .scanner = self, .inner = .{ .io = self.io, .file = file } };
        const root = try builder.build(&reader);
        self.files_hashed += 1;
        defer self.allocator.free(root);
        const cid: Cid = root[0..codec.cid_len].*;

        const gop = try self.remembered.getOrPut(self.allocator, full_path);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, full_path) catch |err| {
                self.remembered.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        errdefer if (!gop.found_existing) {
            self.allocator.free(gop.key_ptr.*);
            self.remembered.removeByPtr(gop.key_ptr);
        };
        if (self.target) |target| try target.setFile(full_path, cid, self.generation, leaves.items);
        gop.value_ptr.* = .{
            .size = reader.inner.offset,
            .mtime_ns = stat.mtime.nanoseconds,
            .ctime_ns = stat.ctime.nanoseconds,
            .inode = @intCast(stat.inode),
            .cid = cid,
            .generation = self.generation,
        };
        if (self.cache) |*c| c.put(full_path, cacheEntry(gop.value_ptr.*)) catch {};
        return .{ .cid = cid, .size = reader.inner.offset, .mtime = mtimeSeconds(stat) };
    }

    /// The leaves of the file DAG at `root`, read from its parent blocks in
    /// the store (leaves themselves are not stored for shared files), or
    /// null when a block is missing. Owned by the caller.
    fn leavesFromStore(self: *Scanner, root: Cid, size: u64) !?[]filestore.Leaf {
        var leaves: std.ArrayList(filestore.Leaf) = .empty;
        defer leaves.deinit(self.allocator);
        const bytes = switch (try self.store.getLocalNode(&root, self.allocator)) {
            .missing, .leaf => {
                // A single leaf, either shared directly or also stored locally.
                if (size > storage.dag.builder.chunk_params.max_size) return null;
                try leaves.append(self.allocator, .{ .cid = root, .offset = 0, .len = @intCast(size) });
                return try leaves.toOwnedSlice(self.allocator);
            },
            .node => |bytes| bytes,
        };
        defer self.allocator.free(bytes);

        var offset: u64 = 0;
        switch (codec.decode(bytes) catch return null) {
            .parent => |links| if (!try self.appendLeaves(links, &offset, &leaves)) return null,
            else => return null,
        }
        if (offset != size) return null;
        return try leaves.toOwnedSlice(self.allocator);
    }

    /// Appends the leaves under a parent's `links`. A balanced DAG keeps
    /// all leaves at one depth, so the first child tells whether these
    /// links are leaves (not stored) or parents.
    fn appendLeaves(self: *Scanner, links: codec.LinkIterator, offset: *u64, out: *std.ArrayList(filestore.Leaf)) !bool {
        var it = links;
        var probe = links;
        const first = probe.next() orelse return true;
        switch (try self.store.getLocalNode(first.cid, self.allocator)) {
            .missing, .leaf => {
                while (it.next()) |link| {
                    if (link.size > storage.dag.builder.chunk_params.max_size) return false;
                    try out.append(self.allocator, .{ .cid = link.cid.*, .offset = offset.*, .len = @intCast(link.size) });
                    offset.* += link.size;
                }
                return true;
            },
            .node => |first_bytes| self.allocator.free(first_bytes),
        }
        while (it.next()) |link| {
            const bytes = try self.store.getLocal(link.cid, self.allocator) orelse return false;
            defer self.allocator.free(bytes);
            switch (codec.decode(bytes) catch return false) {
                .parent => |sub| if (!try self.appendLeaves(sub, offset, out)) return false,
                else => return false,
            }
        }
        return true;
    }

    /// Stored each time: since the last one a collection may have dropped it.
    fn emptyDirCid(self: *Scanner) !Cid {
        const bytes = try codec.encodeDir(self.allocator, &.{});
        defer self.allocator.free(bytes);
        const block = Block.new(bytes);
        try self.store.put(block);
        return block.cid;
    }
};

fn sortEntries(entries: []codec.DirEntry) void {
    std.mem.sort(codec.DirEntry, entries, {}, struct {
        fn lessThan(_: void, a: codec.DirEntry, b: codec.DirEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
}

fn cacheEntry(r: Remembered) @import("scan_cache.zig").Entry {
    return .{
        .size = r.size,
        .mtime_ns = @intCast(std.math.clamp(r.mtime_ns, std.math.minInt(i64), std.math.maxInt(i64))),
        .ctime_ns = @intCast(std.math.clamp(r.ctime_ns, std.math.minInt(i64), std.math.maxInt(i64))),
        .inode = r.inode,
        .cid = r.cid,
    };
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

const LeafCollector = struct {
    allocator: std.mem.Allocator,
    leaves: *std.ArrayList(filestore.Leaf),

    fn sink(self: *LeafCollector) storage.dag.DagBuilder.LeafSink {
        return .{ .ctx = self, .recordFn = record };
    }

    fn record(ctx: *anyopaque, cid: *const [32]u8, offset: u64, len: u32) anyerror!void {
        const self: *LeafCollector = @ptrCast(@alignCast(ctx));
        try self.leaves.append(self.allocator, .{ .cid = cid.*, .offset = offset, .len = len });
    }
};

fn mtimeSeconds(stat: ?std.Io.File.Stat) u64 {
    const s = stat orelse return 0;
    return @intCast(@max(0, @divFloor(s.mtime.nanoseconds, std.time.ns_per_s)));
}

const FileReader = storage.FileReader;

test "scan: progress lists folders not reached yet, and the files done" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    const tree = @import("tree.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "share/a");
    try tmp.dir.createDirPath(io, "share/b/deep");
    try tmp.dir.createDirPath(io, "blocks");
    try tmp.dir.writeFile(io, .{ .sub_path = "share/top.txt", .data = "top" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/a/one.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/b/deep/two.txt", .data = "two" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const blocks = try std.fs.path.join(allocator, &.{ base, "blocks" });
    defer allocator.free(blocks);
    const share = try std.fs.path.join(allocator, &.{ base, "share" });
    defer allocator.free(share);

    var store = try StorageEngine.init(allocator, blocks);
    defer store.deinit();
    var files = filestore.Filestore.init(allocator, io);
    defer files.deinit();
    store.external = files.external();
    var scanner = Scanner.init(allocator, io, &store);
    defer scanner.deinit();
    scanner.target = try files.prepare("share", 1);

    // The first report: after the share's own file, before any subfolder.
    const First = struct {
        store: *StorageEngine,
        root: ?Cid = null,
        read_partial: bool = false,

        fn report(ctx: *anyopaque, partial: Result) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.root != null) return;
            self.root = partial.root;
            const loader = tree.Loader.local(self.store);
            const top = try tree.resolve(allocator, loader, partial.root, "top.txt");
            var buf: [3]u8 = undefined;
            const n = try tree.readAt(allocator, loader, top.cid, 0, &buf);
            self.read_partial = std.mem.eql(u8, "top", buf[0..n]);
        }
    };
    var first: First = .{ .store = &store };
    scanner.progress = .{ .ctx = &first, .reportFn = First.report, .first_ns = 0, .interval_ns = 0 };
    const done = try scanner.scan(share);
    try testing.expect(first.read_partial);

    const loader = tree.Loader.local(&store);
    const partial = try tree.listDir(allocator, loader, &first.root.?);
    defer partial.deinit();
    try testing.expectEqual(@as(usize, 3), partial.entries.len);
    const top = partial.find("top.txt").?;
    try testing.expectEqual(@as(u64, 3), top.size);
    for ([_][]const u8{ "a", "b" }) |pending| {
        const e = partial.find(pending).?;
        try testing.expectEqual(tree.EntryKind.dir, e.kind);
        try testing.expectEqual(@as(u64, 0), e.size);
        try testing.expectEqual(@as(u64, 0), e.mtime);
    }

    // The finished tree has everything, with real folder dates.
    const full = try tree.listDir(allocator, loader, &done.root);
    defer full.deinit();
    try testing.expectEqual(@as(u64, 3), done.files);
    try testing.expect(full.find("b").?.mtime > 0);
    try testing.expectEqual(@as(u64, 3), full.find("b").?.size);
}

test "scan: the placeholder for a folder not reached yet is there each time" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    var store = try StorageEngine.init(testing.allocator, base);
    defer store.deinit();
    var scanner = Scanner.init(testing.allocator, testing.io, &store);
    defer scanner.deinit();
    const cid = try scanner.emptyDirCid();
    // Collected between the first scans of two shares.
    try tmp.dir.deleteFile(testing.io, &std.fmt.bytesToHex(cid, .lower));
    try testing.expect(!store.has(&cid));
    _ = try scanner.emptyDirCid();
    try testing.expect(store.has(&cid));
}
