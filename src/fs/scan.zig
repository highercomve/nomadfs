//! Turns a local folder into a Merkle tree: every regular file becomes a
//! file DAG (DagBuilder) and every directory a dir block (codec.encodeDir)
//! listing its children by name. The folder's root CID changes whenever
//! anything under it changes, and unchanged files reuse their blocks.
//!
//! File bytes are not copied: leaves are recorded as (file, offset, length)
//! and served from the files themselves (filestore.zig); only dir and parent
//! blocks enter the store.
//!
//! Files the file system says are as at the previous scan are not re-read:
//! the share's index has their CIDs (file_index.zig), across restarts too
//! (scan_cache.zig). Symlinks, devices, sockets, names a peer
//! could not map onto its own filesystem, and entries that cannot be read
//! are skipped rather than failing the whole share.
//!
//! A first scan of a large folder takes long, so it can report progress: a
//! root of everything scanned so far, every `Progress.interval_ns``.

const std = @import("std");
const builtin = @import("builtin");
const storage = @import("../storage/mod.zig");
const sync = @import("../sync.zig");
const codec = storage.dag.codec;
const StorageEngine = storage.engine.StorageEngine;
const Block = storage.block.Block;
const filestore = @import("filestore.zig");
const file_index = @import("file_index.zig");
const FileIndex = file_index.FileIndex;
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
    /// The share being scanned. Its folders are stamped with the number of
    /// the scan that last stored them, a folder after everything in it: what
    /// has the root's stamp was in the root's scan, which was finished.
    table: *filestore.Table = undefined,
    /// The chunking buffers, reused for every file (allocated on first use).
    scratch: ?storage.dag.DagBuilder.Scratch = null,
    /// What a folder's listing is read into, a piece at a time: big, so that
    /// a big folder takes few calls. One folder at a time (allocated on first
    /// use).
    listing: ?[]align(@alignOf(usize)) u8 = null,
    /// Set for the next scan only (scan clears it): the root of the last
    /// scan that is still served, so no collection drops its blocks. The dir
    /// blocks that are the same as in it are not written again.
    published: ?Cid = null,
    /// Folders with this stamp, and files last seen by this scan, are part
    /// of `published`.
    published_generation: ?u32 = null,
    /// While this says true, a scan ends soon with error.ScanCancelled,
    /// even in the middle of a file. What it hashed so far is remembered.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// The number of the scan in progress; never 0, which stands for none.
    generation: u32 = 0,
    /// Another share has some of the same files (Filestore.elsewhere).
    overlaps: bool = false,
    files: ?*filestore.Filestore = null,
    /// Set for the next scan only (scan clears it).
    progress: ?Progress = null,
    /// The directories being scanned, outermost first (progress reports).
    frames: std.ArrayList(Frame) = .empty,
    next_report_ns: i96 = 0,
    files_seen: u64 = 0,
    /// Files read and hashed (not reused), since init.
    files_hashed: u64 = 0,
    /// How long reading and hashing them took, since init, and loading scan
    /// caches.
    hash_ms: u64 = 0,
    load_ms: u64 = 0,

    const Frame = struct {
        name: []const u8,
        entries: *std.ArrayList(codec.DirEntry),
        total: *const u64,
        /// The folder's subfolders, in scan order; those from `next_dir`
        /// on aren't reached yet (the one before it is being scanned).
        dirs: []const [:0]const u8,
        next_dir: *const usize,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *StorageEngine) Scanner {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    pub fn deinit(self: *Scanner) void {
        self.frames.deinit(self.allocator);
        if (self.scratch) |*sc| sc.deinit(self.allocator);
        if (self.listing) |buf| self.allocator.free(buf);
    }

    /// Reads what an earlier run learned about the files. Without it every
    /// start re-reads every shared file.
    fn loadCache(self: *Scanner) !void {
        const table = self.table;
        if (table.cache_loaded) return;
        const started = sync.monotonicMillis();
        defer self.load_ms += @intCast(@max(0, sync.monotonicMillis() - started));
        table.cache = ScanCache.open(self.allocator, self.io, self.store.root_dir, &table.index, self.cancel) catch |err| {
            if (err == error.ScanCancelled) return error.ScanCancelled;
            std.debug.print("share '{s}': no scan cache: {any}\n", .{ table.name, err });
            return;
        };
        table.cache_loaded = true;
        std.debug.print("share '{s}': scan cache has {d} files\n", .{ table.name, table.index.files.live });
    }

    /// Builds the tree for the folder of `table`, one of `files`.
    pub fn scan(self: *Scanner, files: *filestore.Filestore, table: *filestore.Table) !Result {
        self.table = table;
        self.files = files;
        const ix = &table.index;
        defer self.progress = null;
        defer self.frames.clearRetainingCapacity();
        const published = self.published;
        self.published = null;
        // One of two shares of the same folder keeps the cache.
        const overlap = files.overlap(table);
        self.overlaps = overlap != .none;
        if (overlap == .same_cache) table.cache_loaded = true else try self.loadCache();
        defer if (table.cache) |*c| c.save(ix) catch |err| std.debug.print("share: saving the scan cache failed: {any}\n", .{err});

        // Why nothing with the root's stamp can have been collected: a scan
        // stamps a folder once its block is stored and its parent will list
        // it (one it leaves out is unstamped), and the root last. So all of
        // them hang from that root, which `published` says is still this
        // share's, and a collection keeps what a share's root reaches.
        // `published` must never be any other root.
        const top = ix.folders.at(0);
        self.published_generation = null;
        if (published) |root| if (top.stamp != 0 and std.mem.eql(u8, &top.cid, &root)) {
            self.published_generation = top.stamp;
        };
        table.scans +%= 1;
        if (table.scans == 0) table.scans = 1;
        self.generation = table.scans;
        self.files_seen = 0;
        if (self.progress) |p| self.next_report_ns = now(self.io) + p.first_ns;

        var dir = try std.Io.Dir.cwd().openDir(self.io, if (table.root.len == 0) std.fs.path.sep_str else table.root, .{ .iterate = true });
        defer dir.close(self.io);
        var count: u64 = 0;
        const size = try self.scanDir(dir, "", 0, 0, &count);
        ix.forgetUnseen(self.generation, Dropped{ .table = table });
        return .{ .root = ix.folders.at(0).cid, .size = size, .files = count };
    }

    const Dropped = struct {
        table: *filestore.Table,

        pub fn drop(self: Dropped, ix: *const FileIndex, folder: u32, name: []const u8) void {
            if (self.table.cache) |*c| c.drop(ix, folder, name) catch {};
        }
    };

    /// Stores the dir block of a folder, unless the published tree has the
    /// same one: a rescan of a big share that changed nothing then writes
    /// nothing.
    fn putDir(self: *Scanner, folder: u32, block: Block) !void {
        const f = self.table.index.folders.at(folder);
        if (f.stamp == 0 or f.stamp != self.published_generation or !std.mem.eql(u8, &f.cid, &block.cid)) try self.store.put(block);
        // Only now that the store has it: a stamp stands for a block.
        f.cid = block.cid;
        f.stamp = self.generation;
    }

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
        if (self.table.cache) |*c| c.flush() catch |err| std.debug.print("share: saving the scan cache failed: {any}\n", .{err});
        try p.reportFn(p.ctx, .{ .root = child_cid, .size = root.size, .files = self.files_seen });
    }

    /// Stamps the folder and records its dir block's CID in the index.
    /// Returns the size of the files under it.
    fn scanDir(self: *Scanner, dir: std.Io.Dir, name: []const u8, folder: u32, depth: u8, files: *u64) anyerror!u64 {
        const ix = &self.table.index;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The whole listing first: the files go before the subfolders (a
        // folder's own files show up before a deep subtree is done), and a
        // progress report can list the subfolders not reached yet.
        var file_names: std.ArrayList([:0]const u8) = .empty;
        var dir_names: std.ArrayList([:0]const u8) = .empty;
        if (self.listing == null) self.listing = try self.allocator.alignedAlloc(u8, .of(usize), 32 * 1024);
        var it: std.Io.Dir.Reader = .init(dir, self.listing.?);
        it.state = .reading; // just opened: nothing to rewind
        while (try it.next(self.io)) |entry| {
            try self.checkCancelled();
            if (!codec.isValidName(entry.name)) continue;
            var kind = entry.kind;
            if (kind == .unknown) {
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch null;
                if (stat) |st| kind = st.kind;
            }
            switch (kind) {
                .file => try file_names.append(arena, try arena.dupeZ(u8, entry.name)),
                .directory => if (depth + 1 < max_depth) try dir_names.append(arena, try arena.dupeZ(u8, entry.name)),
                else => {},
            }
        }

        var entries: std.ArrayList(codec.DirEntry) = try .initCapacity(arena, file_names.items.len + dir_names.items.len);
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
            const built = self.scanFile(dir, folder, file_name) catch |err| {
                if (err == error.ScanCancelled) return err;
                self.skipped(folder, file_name, err);
                continue;
            };
            entries.appendAssumeCapacity(.{
                .name = file_name,
                .cid = built.cid,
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
            var sub = enter(self.io, dir, dir_name) catch |err| {
                self.skipped(folder, dir_name, err);
                continue;
            };
            defer sub.close(self.io);
            const mtime = mtimeSeconds((sub.stat(self.io) catch null));
            const child = try ix.addFolder(folder, dir_name);
            const size = self.scanDir(sub, dir_name, child, depth + 1, files) catch |err| switch (err) {
                error.ScanCancelled => return err,
                else => {
                    self.skipped(folder, dir_name, err);
                    // What this scan stored for it and what is in it is part
                    // of no published tree, and may be collected.
                    ix.unstamp(child);
                    continue;
                },
            };
            entries.appendAssumeCapacity(.{
                .name = dir_name,
                .cid = &ix.folders.at(child).cid,
                .size = size,
                .kind = .dir,
                .mtime = mtime,
            });
            total += size;
        }

        try self.checkCancelled();
        sortEntries(entries.items);
        const bytes = try codec.encodeDir(self.allocator, entries.items);
        defer self.allocator.free(bytes);
        try self.putDir(folder, Block.new(bytes));
        return total;
    }

    fn skipped(self: *Scanner, folder: u32, name: []const u8, err: anyerror) void {
        const ix = &self.table.index;
        const inside = self.allocator.alloc(u8, ix.folderLen(folder)) catch return;
        defer self.allocator.free(inside);
        ix.writeFolder(folder, inside);
        const sep = std.fs.path.sep_str;
        std.debug.print("share: skipping {s}{s}{s}{s}{s}: {any}\n", .{ ix.root, sep, inside, if (inside.len > 0) sep else "", name, err });
    }

    fn checkCancelled(self: *const Scanner) error{ScanCancelled}!void {
        if (self.cancel) |c| if (c.load(.acquire)) return error.ScanCancelled;
        if (self.table.gone.load(.acquire)) return error.ScanCancelled;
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

    /// `cid` points into the index: as long as the scan goes on.
    const Built = struct { cid: *const Cid, size: u64, mtime: u64 };

    fn scanFile(self: *Scanner, dir: std.Io.Dir, folder: u32, name: [:0]const u8) !Built {
        const ix = &self.table.index;
        const stat = try look(self.io, dir, name);
        if (stat.kind != .file) return error.NotRegularFile;
        const hash = hashOf(stat, stat.size);
        const known = ix.findFile(folder, name);
        if (known) |id| if (ix.files.at(id).stat == hash and try self.reuseFile(id, stat.size)) {
            return .{ .cid = &ix.files.at(id).cid, .size = stat.size, .mtime = mtimeSeconds(stat) };
        };
        if (self.overlaps) if (try self.copyFile(folder, name, hash, stat.size)) |id| {
            return .{ .cid = &ix.files.at(id).cid, .size = stat.size, .mtime = mtimeSeconds(stat) };
        };

        var file = try filestore.openRegular(self.io, dir, name);
        defer file.close(self.io);
        return self.hashFile(file, try file.stat(self.io), folder, name);
    }

    /// Whether what the index has of a file that has not changed can stay.
    fn reuseFile(self: *Scanner, id: u32, size: u64) !bool {
        const ix = &self.table.index;
        const f = ix.files.at(id);
        // Its parent blocks are safe if it is in the published tree (see
        // published_generation). Seen by a scan that failed later, they hang
        // from nothing: still there, they are kept from now on; if not, the
        // file is read again.
        if (self.published_generation) |published| {
            if (f.seen != published and !try self.refreshParents(&f.cid, size)) return false;
        }
        // From the scan cache, which doesn't have the leaves.
        if (f.leaves == 0 and size > 0) {
            if (isOneLeaf(size)) {
                try ix.setLeaves(id, &.{.{ .cid = f.cid, .offset = 0, .len = @intCast(size) }});
            } else {
                const leaves = (self.leavesFromStore(f.cid, size) catch null) orelse return false;
                defer self.allocator.free(leaves);
                try ix.setLeaves(id, leaves);
            }
        }
        f.seen = self.generation;
        return true;
    }

    /// Takes what another share has of the same file, unread.
    fn copyFile(self: *Scanner, folder: u32, name: []const u8, hash: u64, size: u64) !?u32 {
        const ix = &self.table.index;
        const inside = try self.allocator.alloc(u8, ix.folderLen(folder));
        defer self.allocator.free(inside);
        ix.writeFolder(folder, inside);
        const path = try std.fs.path.join(self.allocator, &.{ if (ix.root.len == 0) std.fs.path.sep_str else ix.root, inside, name });
        defer self.allocator.free(path);
        const cid = self.files.?.elsewhere(self.table, path, hash) orelse return null;
        if (!try self.refreshParents(&cid, size)) return null;
        const leaves = if (size == 0) &.{} else (self.leavesFromStore(cid, size) catch null) orelse return null;
        defer self.allocator.free(leaves);
        return try self.record(folder, name, hash, &cid, leaves);
    }

    fn record(self: *Scanner, folder: u32, name: []const u8, hash: u64, cid: *const Cid, leaves: []const filestore.Leaf) !u32 {
        const id = try self.table.index.setFile(folder, name, hash, cid, self.generation, leaves);
        if (self.table.cache) |*c| c.put(&self.table.index, folder, name, hash, cid) catch {};
        return id;
    }

    /// The chunker never cuts one this small: its root is its only leaf.
    fn isOneLeaf(size: u64) bool {
        return size > 0 and size <= storage.dag.builder.chunk_params.min_size;
    }

    /// Refreshes the parent blocks of the file DAG at `root` (its leaves are
    /// the file itself); false when one is missing.
    fn refreshParents(self: *Scanner, root: *const Cid, size: u64) !bool {
        if (isOneLeaf(size)) return true;
        // First, so that none can go between looking and refreshing.
        if (!self.store.refresh(root)) return size > 0 and size <= storage.dag.builder.chunk_params.max_size; // one leaf; an empty file's is stored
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

    fn hashFile(self: *Scanner, file: std.Io.File, stat: std.Io.File.Stat, folder: u32, name: []const u8) !Built {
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
            .leaf_sink = collector.sink(),
            .scratch = &self.scratch.?,
        };
        var reader = HashReader{ .scanner = self, .inner = .{ .io = self.io, .file = file } };
        const root = try builder.build(&reader);
        self.files_hashed += 1;
        defer self.allocator.free(root);
        const cid: Cid = root[0..codec.cid_len].*;

        // The size as read: if it differs, the next scan reads it again.
        const size = reader.inner.offset;
        const id = try self.record(folder, name, hashOf(stat, size), &cid, leaves.items);
        return .{ .cid = &self.table.index.files.at(id).cid, .size = size, .mtime = mtimeSeconds(stat) };
    }

    /// The leaves of the file DAG at `root`, read from its parent blocks in
    /// the store (leaves themselves are not stored for shared files), or
    /// null when a block is missing. Owned by the caller.
    fn leavesFromStore(self: *Scanner, root: Cid, size: u64) !?[]filestore.Leaf {
        var leaves: std.ArrayList(filestore.Leaf) = .empty;
        defer leaves.deinit(self.allocator);
        if (isOneLeaf(size)) {
            try leaves.append(self.allocator, .{ .cid = root, .offset = 0, .len = @intCast(size) });
            return try leaves.toOwnedSlice(self.allocator);
        }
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
    std.mem.sortUnstable(codec.DirEntry, entries, {}, struct {
        fn lessThan(_: void, a: codec.DirEntry, b: codec.DirEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
}

/// Whether `look` and `enter` call the system themselves. std's calls copy the
/// name to a buffer of 4 KB, which safe builds fill first each time: a good
/// part of what a rescan of a million files took. Not on Android, where old
/// versions stop a program that makes a call they don't know.
const direct = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const linux = std.os.linux;

/// Opens the folder `name` in `dir` to list it, not following a link.
fn enter(io: std.Io, dir: std.Io.Dir, name: [:0]const u8) !std.Io.Dir {
    if (direct) {
        const rc = linux.openat(dir.handle, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) == .SUCCESS) return .{ .handle = @intCast(rc) };
    }
    return dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
}

/// What the file system says of `name`, not following a link.
fn look(io: std.Io, dir: std.Io.Dir, name: [:0]const u8) !std.Io.File.Stat {
    if (!direct) return dir.statFile(io, name, .{ .follow_symlinks = false });
    while (true) {
        var stx: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
        switch (linux.errno(linux.statx(dir.handle, name, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, mask, &stx))) {
            .SUCCESS => return std.Io.Threaded.statFromLinux(&stx),
            .INTR => {},
            // The rare ones (a file that just went): std has their names.
            else => return dir.statFile(io, name, .{ .follow_symlinks = false }),
        }
    }
}

fn hashOf(stat: std.Io.File.Stat, size: u64) u64 {
    const ns = struct {
        fn of(t: std.Io.Timestamp) i64 {
            return std.math.lossyCast(i64, t.nanoseconds);
        }
    };
    return file_index.statHash(size, ns.of(stat.mtime), ns.of(stat.ctime), @intCast(stat.inode));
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
    const table = try files.prepare("share", share, 1);
    defer files.release(table);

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
    const done = try scanner.scan(&files, table);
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
