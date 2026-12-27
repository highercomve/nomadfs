//! What this device knows of one shared folder: its folders and files, and
//! where each chunk's bytes sit in them. A share can have a million files, so
//! every byte per file counts:
//!
//! - A name is kept once, without its path; a path is put together only when
//!   a file is opened (locate).
//! - A file of one chunk, as most are, is its own chunk record.
//! - Records are addressed by number, in pages that never move. Growing adds
//!   a page and copies nothing.
//! - The hash tables are chains through the records and grow by one or two
//!   buckets per insert (linear hashing): nothing is ever rehashed as a whole.
//!
//! One thread (the scanner) changes it. That thread may read without the
//! lock; every other reader, and every change a reader can see, takes it.

const std = @import("std");
const sync = @import("../sync.zig");
const codec = @import("../storage/mod.zig").dag.codec;
const Allocator = std.mem.Allocator;

pub const Cid = codec.Cid;

/// Where a chunk's bytes are in its file.
pub const Leaf = struct { cid: Cid, offset: u64, len: u32 };

/// Shared by all the indexes one reader looks through.
pub const Guard = struct {
    mutex: sync.Mutex = .{},
    /// Changes whenever a location goes away, or may have moved in the order
    /// `locate` tells them.
    revision: u64 = 0,
};

pub const none: u32 = std.math.maxInt(u32);
/// A number with this bit is a chunk of a file that has several, else a file.
const chunk_bit: u32 = 1 << 31;
/// Under zigward's biggest small class, its 8 check bytes included.
const page_bytes = 32 * 1024 - 64;
const batch = 1024;
/// So that a page more still leaves chunk_bit free.
const max_records = chunk_bit - page_bytes;

pub const Folder = struct {
    cid: Cid = undefined,
    parent: u32,
    name: u32 = none,
    next: u32 = none,
    /// The scan that stored its dir block, 0: none did.
    stamp: u32 = 0,
};

pub const File = struct {
    cid: Cid = undefined,
    /// What the file system said of the content `cid` is of (statHash).
    stat: u64 align(4) = 0,
    folder: u32,
    name: u32 = none,
    next_name: u32 = none,
    /// Length of its only chunk, or its first chunk's number. 0: it is empty,
    /// or came from the scan cache and its chunks are not known yet.
    leaves: u32 = 0,
    next: u32 = none,
    same: u32 = none,
    /// The scan that last saw it.
    seen: u32 = 0,
};

const Chunk = struct {
    /// Half the CID: what is read is hashed and compared whole.
    cid: [16]u8,
    at: At align(4),
    file: u32,
    more: u32,
    next: u32 = none,
    same: u32 = none,

    const At = packed struct(u64) { len: u21, offset: u43 };
};

comptime {
    std.debug.assert(@sizeOf(Folder) == 48 and @sizeOf(File) == 68 and @sizeOf(Chunk) == 40);
    // A name's length is one byte.
    std.debug.assert(codec.max_name_len == 255);
}

/// Records by number, in pages; a page also holds its records' names.
fn Pool(comptime T: type) type {
    const named = @hasField(T, "name");
    return struct {
        pages: std.ArrayList(*Page) = .empty,
        len: u32 = 0,
        free: u32 = none,
        live: u32 = 0,

        const Self = @This();
        pub const per_page = (page_bytes - 32) / @sizeOf(T);
        const Page = struct {
            items: [per_page]T,
            names: if (named) std.ArrayList(u8) else void,
            garbage: if (named) u32 else void,
        };

        fn deinit(self: *Self, a: Allocator) void {
            for (self.pages.items) |p| {
                if (named) p.names.deinit(a);
                a.destroy(p);
            }
            self.pages.deinit(a);
        }
        pub fn at(self: *const Self, id: u32) *T {
            return &self.pages.items[id / per_page].items[id % per_page];
        }
        /// After this, `n` calls of `take` cannot fail.
        fn reserve(self: *Self, a: Allocator, n: usize) !void {
            const want = self.live + n;
            if (want >= max_records) return error.TooManyFiles;
            while (self.pages.items.len * per_page < want) {
                try self.pages.ensureUnusedCapacity(a, 1);
                const p = try a.create(Page);
                if (named) {
                    p.names = .empty;
                    p.garbage = 0;
                }
                self.pages.appendAssumeCapacity(p);
            }
        }
        fn take(self: *Self, value: T) u32 {
            const id = if (self.free != none) self.free else self.len;
            if (id == self.free) self.free = self.at(id).next else self.len += 1;
            self.at(id).* = value;
            self.live += 1;
            return id;
        }
        fn give(self: *Self, id: u32) void {
            if (named) {
                self.pages.items[id / per_page].garbage += 1 + @as(u32, @intCast(self.nameOf(id).len));
                self.at(id).name = none;
            }
            self.dropUnnamed(id);
        }
        /// Undoes `take` of a record that got no name.
        fn dropUnnamed(self: *Self, id: u32) void {
            self.at(id).next = self.free;
            self.free = id;
            self.live -= 1;
        }
        pub fn isLive(self: *const Self, id: u32) bool {
            return self.at(id).name != none;
        }
        pub fn nameOf(self: *const Self, id: u32) []const u8 {
            const names = self.pages.items[id / per_page].names.items;
            const start = self.at(id).name;
            return names[start + 1 ..][0..names[start]];
        }
        fn setName(self: *Self, a: Allocator, id: u32, name: []const u8) !void {
            const p = self.pages.items[id / per_page];
            const need = 1 + name.len;
            if (p.names.capacity - p.names.items.len < need) {
                // Into a new buffer, without the names no record has any more.
                const used = p.names.items.len - p.garbage + need;
                var fresh: std.ArrayList(u8) = try .initCapacity(a, used + used / 8 + 16);
                for (&p.items, 0..) |*item, i| {
                    const other = id - id % per_page + @as(u32, @intCast(i));
                    if (other >= self.len) break;
                    if (item.name == none) continue;
                    const text = p.names.items[item.name..][0 .. 1 + @as(usize, p.names.items[item.name])];
                    item.name = @intCast(fresh.items.len);
                    fresh.appendSliceAssumeCapacity(text);
                }
                p.names.deinit(a);
                p.names = fresh;
                p.garbage = 0;
            }
            self.at(id).name = @intCast(p.names.items.len);
            p.names.appendAssumeCapacity(@intCast(name.len));
            p.names.appendSliceAssumeCapacity(name);
        }
    };
}

/// Heads of the chains of a hash table (linear hashing).
const Heads = struct {
    pages: std.ArrayList(*Page) = .empty,
    len: u32 = 0,
    count: u32 = 0,

    const per_page = page_bytes / 4;
    const Page = [per_page]u32;

    /// The first bucket, without which there is nowhere to insert.
    fn start(self: *Heads, a: Allocator) !void {
        try self.pages.ensureUnusedCapacity(a, 1);
        self.pages.appendAssumeCapacity(try a.create(Page));
        self.len = 1;
        self.at(0).* = none;
    }
    fn deinit(self: *Heads, a: Allocator) void {
        for (self.pages.items) |p| a.destroy(p);
        self.pages.deinit(a);
    }
    pub fn at(self: *const Heads, i: u32) *u32 {
        return &self.pages.items[i / per_page][i % per_page];
    }
    fn of(self: *const Heads, hash: u32) *u32 {
        const mask = std.math.ceilPowerOfTwoAssert(u32, self.len) - 1;
        const i = hash & mask;
        return self.at(if (i < self.len) i else i & (mask >> 1));
    }
    /// One more bucket, split off an old one. Out of memory only makes the
    /// chains longer. `view` has hashOf(id) and next(id).
    fn grow(self: *Heads, a: Allocator, view: anytype) void {
        if (self.len == 1 << 31) return;
        if (self.len / per_page == self.pages.items.len) {
            self.pages.ensureUnusedCapacity(a, 1) catch return;
            self.pages.appendAssumeCapacity(a.create(Page) catch return);
        }
        const new = self.len;
        self.len += 1;
        self.at(new).* = none;
        var from = self.at(new - std.math.floorPowerOfTwo(u32, new));
        const to = self.at(new);
        while (from.* != none) {
            const id = from.*;
            const next = view.next(id);
            if (self.of(view.hashOf(id)) == to) {
                from.* = next.*;
                next.* = to.*;
                to.* = id;
            } else from = next;
        }
    }
    fn insert(self: *Heads, a: Allocator, view: anytype, id: u32) void {
        self.count += 1;
        for (0..2) |_| if (@as(u64, self.count) * @TypeOf(view).buckets_each > self.len) self.grow(a, view);
        const head = self.of(view.hashOf(id));
        view.next(id).* = head.*;
        head.* = id;
    }
    fn remove(self: *Heads, view: anytype, id: u32) void {
        var p = self.of(view.hashOf(id));
        while (p.* != id) p = view.next(p.*);
        p.* = view.next(id).*;
        self.count -= 1;
    }
};

const separators = if (@import("builtin").os.tag == .windows) "/\\" else "/";

fn nameHash(parent: u32, name: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(parent, name));
}

/// Two of these are only ever compared: a file with the same one has not
/// changed. Fixed for good, it is in the scan cache.
pub fn statHash(size: u64, mtime_ns: i64, ctime_ns: i64, inode: u64) u64 {
    const v = [4]u64{ size, @bitCast(mtime_ns), @bitCast(ctime_ns), inode };
    var bytes: [32]u8 = undefined;
    for (v, 0..) |x, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], x, .little);
    return std.hash.XxHash64.hash(0, &bytes);
}

pub const FileIndex = struct {
    a: Allocator,
    guard: *Guard,
    /// The shared folder's path, without a separator at its end. Borrowed.
    root: []const u8,
    folders: Pool(Folder) = .{},
    files: Pool(File) = .{},
    chunks: Pool(Chunk) = .{},
    by_folder: Heads = .{},
    by_file: Heads = .{},
    by_cid: Heads = .{},

    const FolderView = struct {
        const buckets_each = 1;
        ix: *const FileIndex,
        fn next(v: @This(), id: u32) *u32 {
            return &v.ix.folders.at(id).next;
        }
        fn hashOf(v: @This(), id: u32) u32 {
            return nameHash(v.ix.folders.at(id).parent, v.ix.folders.nameOf(id));
        }
    };
    const FileView = struct {
        const buckets_each = 1;
        ix: *const FileIndex,
        fn next(v: @This(), id: u32) *u32 {
            return &v.ix.files.at(id).next_name;
        }
        fn hashOf(v: @This(), id: u32) u32 {
            return nameHash(v.ix.files.at(id).folder, v.ix.files.nameOf(id));
        }
    };
    const CidView = struct {
        /// Twice as many: a CID that is not here costs one read, not two.
        const buckets_each = 2;
        ix: *const FileIndex,
        fn cid(v: @This(), id: u32) *const [16]u8 {
            return if (id & chunk_bit != 0) &v.ix.chunks.at(id ^ chunk_bit).cid else v.ix.files.at(id).cid[0..16];
        }
        fn next(v: @This(), id: u32) *u32 {
            return if (id & chunk_bit != 0) &v.ix.chunks.at(id ^ chunk_bit).next else &v.ix.files.at(id).next;
        }
        fn same(v: @This(), id: u32) *u32 {
            return if (id & chunk_bit != 0) &v.ix.chunks.at(id ^ chunk_bit).same else &v.ix.files.at(id).same;
        }
        fn file(v: @This(), id: u32) u32 {
            return if (id & chunk_bit != 0) v.ix.chunks.at(id ^ chunk_bit).file else id;
        }
        fn hashOf(v: @This(), id: u32) u32 {
            return std.mem.readInt(u32, v.cid(id)[0..4], .little);
        }
        fn find(v: @This(), key: *const [16]u8) u32 {
            var id = v.ix.by_cid.of(std.mem.readInt(u32, key[0..4], .little)).*;
            while (id != none) : (id = v.next(id).*) if (std.mem.eql(u8, v.cid(id), key)) break;
            return id;
        }
    };

    pub fn init(a: Allocator, guard: *Guard, root: []const u8) !FileIndex {
        var ix: FileIndex = .{ .a = a, .guard = guard, .root = root };
        errdefer ix.deinit();
        inline for (.{ "by_folder", "by_file", "by_cid" }) |f| try @field(ix, f).start(a);
        _ = try ix.addFolder(none, "");
        return ix;
    }
    pub fn deinit(ix: *FileIndex) void {
        inline for (.{ "folders", "files", "chunks", "by_folder", "by_file", "by_cid" }) |f| @field(ix, f).deinit(ix.a);
    }

    pub fn findFolder(ix: *const FileIndex, parent: u32, name: []const u8) ?u32 {
        var id = ix.by_folder.of(nameHash(parent, name)).*;
        while (id != none) : (id = ix.folders.at(id).next)
            if (ix.folders.at(id).parent == parent and std.mem.eql(u8, ix.folders.nameOf(id), name)) return id;
        return null;
    }
    pub fn findFile(ix: *const FileIndex, folder: u32, name: []const u8) ?u32 {
        var id = ix.by_file.of(nameHash(folder, name)).*;
        while (id != none) : (id = ix.files.at(id).next_name)
            if (ix.files.at(id).folder == folder and std.mem.eql(u8, ix.files.nameOf(id), name)) return id;
        return null;
    }

    pub fn addFolder(ix: *FileIndex, parent: u32, name: []const u8) !u32 {
        if (ix.findFolder(parent, name)) |id| return id;
        ix.guard.mutex.lock();
        defer ix.guard.mutex.unlock();
        try ix.folders.reserve(ix.a, 1);
        const id = ix.folders.take(.{ .parent = parent });
        errdefer ix.folders.dropUnnamed(id);
        try ix.folders.setName(ix.a, id, name);
        ix.by_folder.insert(ix.a, FolderView{ .ix = ix }, id);
        return id;
    }

    /// Records what `name` in `folder` holds now. When it fails, what was
    /// known of the file still is.
    pub fn setFile(ix: *FileIndex, folder: u32, name: []const u8, stat: u64, cid: *const Cid, seen: u32, leaves: []const Leaf) !u32 {
        try checkLeaves(leaves);
        const id = blk: {
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            if (!isWhole(cid, leaves)) try ix.chunks.reserve(ix.a, leaves.len);
            if (ix.findFile(folder, name)) |id| break :blk id;
            try ix.files.reserve(ix.a, 1);
            const id = ix.files.take(.{ .folder = folder });
            errdefer ix.files.dropUnnamed(id);
            try ix.files.setName(ix.a, id, name);
            ix.by_file.insert(ix.a, FileView{ .ix = ix }, id);
            break :blk id;
        };
        ix.replace(id, cid, leaves);
        const file = ix.files.at(id);
        file.stat = stat;
        file.seen = seen;
        return id;
    }

    /// Records where the chunks of a file from the scan cache are.
    pub fn setLeaves(ix: *FileIndex, id: u32, leaves: []const Leaf) !void {
        try checkLeaves(leaves);
        const cid = &ix.files.at(id).cid;
        if (!isWhole(cid, leaves)) {
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            try ix.chunks.reserve(ix.a, leaves.len);
        }
        ix.replace(id, cid, leaves);
    }

    fn checkLeaves(leaves: []const Leaf) !void {
        for (leaves) |l| {
            if (l.offset > std.math.maxInt(@FieldType(Chunk.At, "offset")) or l.len > std.math.maxInt(@FieldType(Chunk.At, "len"))) return error.FileTooBig;
        }
    }

    /// Whether the file is its own only chunk.
    fn isWhole(cid: *const Cid, leaves: []const Leaf) bool {
        return leaves.len == 1 and std.mem.eql(u8, cid, &leaves[0].cid);
    }

    /// The old locations go and the new ones come, in batches: a reader in
    /// between finds one or the other, or misses. Cannot fail: the
    /// caller has reserved the chunks.
    fn replace(ix: *FileIndex, id: u32, cid: *const Cid, leaves: []const Leaf) void {
        while (ix.unlinkSome(id)) {}
        const file = ix.files.at(id);
        const whole = isWhole(cid, leaves);
        {
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            file.cid = cid.*;
            if (whole) {
                file.leaves = leaves[0].len;
                if (file.leaves > 0) ix.link(id);
            }
        }
        var i = if (whole) 0 else leaves.len;
        while (i > 0) {
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            const stop = i -| batch;
            while (i > stop) {
                i -= 1;
                const l = &leaves[i];
                if (ix.holds(id, l.cid[0..16])) continue;
                const c = ix.chunks.take(.{ .cid = l.cid[0..16].*, .at = .{ .len = @intCast(l.len), .offset = @intCast(l.offset) }, .file = id, .more = file.leaves }) | chunk_bit;
                file.leaves = c;
                ix.link(c);
            }
        }
    }

    /// Whether the file being recorded has this chunk already. Once per file
    /// is enough: a big empty image is the same chunk many thousand times.
    fn holds(ix: *const FileIndex, id: u32, cid: *const [16]u8) bool {
        const v = CidView{ .ix = ix };
        const first = v.find(cid);
        if (first == none) return false;
        // `link` puts the newest right behind the first.
        const newest = v.same(first).*;
        return v.file(first) == id or (newest != none and v.file(newest) == id);
    }

    /// Takes up to `batch` of a file's locations away; true while there may be more.
    fn unlinkSome(ix: *FileIndex, id: u32) bool {
        const file = ix.files.at(id);
        if (file.leaves == 0) return false;
        ix.guard.mutex.lock();
        defer ix.guard.mutex.unlock();
        ix.guard.revision +%= 1;
        if (file.leaves & chunk_bit == 0) {
            ix.unlink(id);
            file.leaves = 0;
            return false;
        }
        for (0..batch) |_| {
            const c = file.leaves;
            if (c == 0) return false;
            ix.unlink(c);
            file.leaves = ix.chunks.at(c ^ chunk_bit).more;
            ix.chunks.give(c ^ chunk_bit);
        }
        return true;
    }

    /// The first location of a CID is in the hash chain; the others hang
    /// from it in a list of their own, where `next` is the one before.
    fn link(ix: *FileIndex, id: u32) void {
        const v = CidView{ .ix = ix };
        const first = v.find(v.cid(id));
        if (first == none) {
            v.same(id).* = none;
            return ix.by_cid.insert(ix.a, v, id);
        }
        const after = v.same(first).*;
        v.same(id).* = after;
        v.next(id).* = first;
        if (after != none) v.next(after).* = id;
        v.same(first).* = id;
    }
    fn unlink(ix: *FileIndex, id: u32) void {
        const v = CidView{ .ix = ix };
        const after = v.same(id).*;
        var p = ix.by_cid.of(v.hashOf(id));
        while (p.* != none and p.* != id) p = v.next(p.*);
        if (p.* == none) { // not the first of its CID
            const before = v.next(id).*;
            v.same(before).* = after;
            if (after != none) v.next(after).* = before;
        } else if (after != none) {
            v.next(after).* = v.next(id).*;
            p.* = after;
        } else {
            p.* = v.next(id).*;
            ix.by_cid.count -= 1;
        }
    }

    pub fn removeFile(ix: *FileIndex, id: u32) void {
        while (ix.unlinkSome(id)) {}
        ix.guard.mutex.lock();
        defer ix.guard.mutex.unlock();
        ix.by_file.remove(FileView{ .ix = ix }, id);
        ix.files.give(id);
    }

    /// Caller holds the lock.
    pub fn has(ix: *const FileIndex, cid: *const Cid) bool {
        return (CidView{ .ix = ix }).find(cid[0..16]) != none;
    }

    /// Chunks known, and records and bytes held, for logs and tests.
    pub fn chunkCount(ix: *const FileIndex) u32 {
        return ix.by_cid.count;
    }

    pub const Location = struct { path: []const u8, offset: u64, len: u32 };

    /// Where to start with the places that have `cid`: a number for `nextPlace` and
    /// `locate`, good while the guard's revision stays. `none`: nowhere.
    /// Caller holds the lock, for these three.
    pub fn firstPlace(ix: *const FileIndex, cid: *const Cid) u32 {
        return (CidView{ .ix = ix }).find(cid[0..16]);
    }
    pub fn nextPlace(ix: *const FileIndex, at: u32) u32 {
        return (CidView{ .ix = ix }).same(at).*;
    }
    /// The place itself, its path in `buf`; null when that is too short.
    pub fn locate(ix: *const FileIndex, at: u32, buf: []u8) ?Location {
        if (at & chunk_bit == 0) return .{ .path = ix.pathOf(at, buf) orelse return null, .offset = 0, .len = ix.files.at(at).leaves };
        const c = ix.chunks.at(at ^ chunk_bit);
        return .{ .path = ix.pathOf(c.file, buf) orelse return null, .offset = c.at.offset, .len = c.at.len };
    }

    /// The file's length if it is its own only chunk, else 0.
    pub fn wholeLen(ix: *const FileIndex, id: u32) u32 {
        const leaves = ix.files.at(id).leaves;
        return if (leaves & chunk_bit == 0) leaves else 0;
    }
    /// Written from the end of `buf` backwards; null when it is too short.
    fn pathOf(ix: *const FileIndex, file: u32, buf: []u8) ?[]const u8 {
        const name = ix.files.nameOf(file);
        const folder = ix.files.at(file).folder;
        const inside = ix.folderLen(folder);
        const len = ix.root.len + 1 + inside + @intFromBool(inside > 0) + name.len;
        if (len > buf.len) return null;
        const out = buf[buf.len - len ..];
        @memcpy(out[0..ix.root.len], ix.root);
        out[ix.root.len] = std.fs.path.sep;
        ix.writeFolder(folder, out[ix.root.len + 1 ..][0..inside]);
        if (inside > 0) out[ix.root.len + 1 + inside] = std.fs.path.sep;
        @memcpy(out[len - name.len ..], name);
        return out;
    }

    /// How long the path of `folder` below the root is (writeFolder).
    pub fn folderLen(ix: *const FileIndex, folder: u32) usize {
        var len: usize = 0;
        var id = folder;
        while (id != 0) : (id = ix.folders.at(id).parent) len += ix.folders.nameOf(id).len + 1;
        return len -| 1;
    }
    pub fn writeFolder(ix: *const FileIndex, folder: u32, out: []u8) void {
        var end = out.len;
        var id = folder;
        while (id != 0) : (id = ix.folders.at(id).parent) {
            const name = ix.folders.nameOf(id);
            end -= name.len;
            @memcpy(out[end..][0..name.len], name);
            if (end == 0) break;
            end -= 1;
            out[end] = std.fs.path.sep;
        }
    }

    /// The folder at `path` below the root ("": the root itself).
    pub fn folderAt(ix: *const FileIndex, path: []const u8) ?u32 {
        var id: u32 = 0;
        var names = std.mem.tokenizeAny(u8, path, separators);
        while (names.next()) |name| id = ix.findFolder(id, name) orelse return null;
        return id;
    }
    /// The same, with the folders on the way added.
    pub fn makeFolder(ix: *FileIndex, path: []const u8) !u32 {
        var id: u32 = 0;
        var names = std.mem.tokenizeAny(u8, path, separators);
        while (names.next()) |name| {
            if (!codec.isValidName(name)) return error.InvalidName;
            id = try ix.addFolder(id, name);
        }
        return id;
    }
    /// The part of `path` below the root, or null when it is somewhere else.
    pub fn below(ix: *const FileIndex, path: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, ix.root)) return null;
        const rest = path[ix.root.len..];
        if (rest.len > 0 and !std.fs.path.isSep(rest[0])) return null;
        return std.mem.trimStart(u8, rest, separators);
    }

    /// Ends a scan: what it did not see goes, and what is in a folder it left
    /// out (unstamp). `dropped.drop(ix, id)` is told of each file.
    pub fn forgetUnseen(ix: *FileIndex, generation: u32, dropped: anytype) void {
        for (0..ix.files.len) |i| {
            const id: u32 = @intCast(i);
            const f = ix.files.at(id);
            if (f.name == none) continue;
            if (f.seen == generation and ix.folders.at(f.folder).stamp == generation) continue;
            dropped.drop(ix, id);
            ix.removeFile(id);
        }
        for (1..ix.folders.len) |i| {
            const id: u32 = @intCast(i);
            if (!ix.folders.isLive(id) or ix.folders.at(id).stamp == generation) continue;
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            ix.by_folder.remove(FolderView{ .ix = ix }, id);
            ix.folders.give(id);
        }
        // Out of memory: it stays as it is until the next time.
        if (ix.sparse()) ix.rebuild() catch {};
    }

    /// Takes back the stamps this scan gave below `top`, a folder it leaves
    /// out after all: they hang from no published tree.
    pub fn unstamp(ix: *FileIndex, top: u32, generation: u32) void {
        for (0..ix.folders.len) |i| {
            var up: u32 = @intCast(i);
            if (!ix.folders.isLive(up) or ix.folders.at(up).stamp != generation) continue;
            while (up != none and up != top) up = ix.folders.at(up).parent;
            if (up == top) ix.folders.at(@intCast(i)).stamp = 0;
        }
    }

    /// Whether less than half of what the records take is in use.
    fn sparse(ix: *const FileIndex) bool {
        const bytes = struct {
            fn of(p: anytype, n: usize) usize {
                return n * @sizeOf(@TypeOf(p.at(0).*));
            }
        }.of;
        const used = bytes(ix.files, ix.files.live) + bytes(ix.folders, ix.folders.live) + bytes(ix.chunks, ix.chunks.live);
        const held = (ix.files.pages.items.len + ix.folders.pages.items.len + ix.chunks.pages.items.len) * page_bytes;
        return held > 4 * page_bytes and used < held / 2;
    }

    /// A tight copy, made without the lock, takes this one's place.
    pub fn rebuild(ix: *FileIndex) !void {
        var private: Guard = .{};
        var out: FileIndex = try .init(ix.a, &private, ix.root);
        errdefer out.deinit();
        const map = try ix.a.alloc(u32, ix.folders.len);
        defer ix.a.free(map);
        var n: u32 = 0;
        for (map, 0..) |*m, i| if (ix.folders.isLive(@intCast(i))) {
            m.* = n;
            n += 1;
        };
        for (map, 0..) |m, i| if (ix.folders.isLive(@intCast(i))) {
            const f = ix.folders.at(@intCast(i));
            const id = try out.addFolder(if (f.parent == none) none else map[f.parent], ix.folders.nameOf(@intCast(i)));
            std.debug.assert(id == m);
            out.folders.at(id).cid = f.cid;
            out.folders.at(id).stamp = f.stamp;
        };
        var leaves: std.ArrayList(Leaf) = .empty;
        defer leaves.deinit(ix.a);
        for (0..ix.files.len) |i| {
            const f = ix.files.at(@intCast(i));
            if (f.name == none) continue;
            leaves.clearRetainingCapacity();
            var c = f.leaves;
            if (c != 0 and c & chunk_bit == 0) try leaves.append(ix.a, .{ .cid = f.cid, .offset = 0, .len = c });
            while (c & chunk_bit != 0) {
                const chunk = ix.chunks.at(c ^ chunk_bit);
                var cid: Cid = @splat(0);
                cid[0..16].* = chunk.cid;
                try leaves.append(ix.a, .{ .cid = cid, .offset = chunk.at.offset, .len = chunk.at.len });
                c = chunk.more;
            }
            _ = try out.setFile(map[f.folder], ix.files.nameOf(@intCast(i)), f.stat, &f.cid, f.seen, leaves.items);
        }
        out.guard = ix.guard;
        {
            ix.guard.mutex.lock();
            defer ix.guard.mutex.unlock();
            std.mem.swap(FileIndex, ix, &out);
            ix.guard.revision +%= 1;
        }
        out.deinit();
    }
};

const testing = std.testing;

fn cidOf(n: u64) Cid {
    var c: Cid = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&n), &c, .{});
    // Few hash values: long chains, shared by different CIDs.
    if (n % 3 == 0) c[0..4].* = .{ 1, 0, 0, 0 };
    return c;
}
const Drop = struct {
    n: usize = 0,
    pub fn drop(self: *Drop, _: *const FileIndex, _: u32) void {
        self.n += 1;
    }
};
const MFile = struct { cids: [40]u64, n: usize, stat: u64 };
const Model = std.StringArrayHashMapUnmanaged(MFile);
const universe = 60;

fn check(ix: *FileIndex, model: *const Model, a: std.mem.Allocator) !void {
    try testing.expectEqual(model.count(), ix.files.live);
    var buf: [4096]u8 = undefined;
    for (0..universe) |n| {
        const cid = cidOf(n);
        var want: usize = 0;
        // Once per file, however often the file has it.
        for (model.values()) |f| want += @intFromBool(std.mem.indexOfScalar(u64, f.cids[0..f.n], n) != null);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| a.free(k.*);
            seen.deinit(a);
        }
        var got: usize = 0;
        var place = ix.firstPlace(&cid);
        while (place != none) : (place = ix.nextPlace(place)) {
            const at = ix.locate(place, &buf).?;
            got += 1;
            const f = model.get(at.path) orelse return error.WrongPath;
            const i: usize = @intCast(at.offset / 1000);
            try testing.expect(i < f.n and f.cids[i] == n);
            try testing.expectEqual(@as(u32, @intCast(1 + n)), at.len);
            const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ at.path, i });
            const gop = try seen.getOrPut(a, key);
            try testing.expect(!gop.found_existing);
        }
        try testing.expectEqual(want, got);
    }
}

fn run(seed: u64, a: std.mem.Allocator, failing: ?*std.testing.FailingAllocator) !void {
    const ga = testing.allocator;
    var guard: Guard = .{};
    var ix = try FileIndex.init(a, &guard, "/r");
    defer ix.deinit();
    var model: Model = .empty;
    defer {
        for (model.keys()) |k| ga.free(k);
        model.deinit(ga);
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var gen: u32 = 0;
    for (0..12) |_| {
        gen += 1;
        ix.folders.at(0).stamp = gen;
        // One scan: each file is kept, changed, gone or new.
        const spread = r.intRangeAtMost(usize, 1, 250);
        for (0..spread) |_| {
            var fb: [16]u8 = undefined;
            var nb: [16]u8 = undefined;
            const fname = try std.fmt.bufPrint(&fb, "d{d}", .{r.uintLessThan(u32, 12)});
            const name = try std.fmt.bufPrint(&nb, "file{d}", .{r.uintLessThan(u32, 50)});
            if (failing) |f| if (r.uintLessThan(u32, 4) == 0) {
                f.fail_index = f.alloc_index + r.uintLessThan(u32, 3);
            };
            defer if (failing) |f| {
                f.fail_index = std.math.maxInt(usize);
            };
            const top = ix.addFolder(0, "top") catch continue;
            const folder = ix.addFolder(top, fname) catch continue;
            ix.folders.at(top).stamp = gen;
            ix.folders.at(folder).stamp = gen;
            var pb: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&pb, "/r/top/{s}/{s}", .{ fname, name });
            if (ix.findFile(folder, name)) |id| {
                const m = model.get(path) orelse return error.NotInModel;
                try testing.expectEqual(m.stat, ix.files.at(id).stat);
                if (r.boolean()) {
                    ix.files.at(id).seen = gen;
                    continue;
                }
            } else try testing.expect(model.get(path) == null);
            var f: MFile = .{ .cids = undefined, .n = if (r.boolean()) 1 else r.uintLessThan(usize, 40), .stat = r.int(u64) };
            var leaves: [40]Leaf = undefined;
            for (0..f.n) |i| {
                f.cids[i] = r.uintLessThan(u64, universe);
                leaves[i] = .{ .cid = cidOf(f.cids[i]), .offset = i * 1000, .len = @intCast(1 + f.cids[i]) };
            }
            const cid = if (f.n == 1) leaves[0].cid else cidOf(r.int(u64));
            // Failed: what was there stays.
            _ = ix.setFile(folder, name, f.stat, &cid, gen, leaves[0..f.n]) catch continue;
            const gop = try model.getOrPut(ga, path);
            if (!gop.found_existing) gop.key_ptr.* = try ga.dupe(u8, path);
            gop.value_ptr.* = f;
        }
        try check(&ix, &model, ga);
        if (r.uintLessThan(u32, 3) == 0) { // the scan ends: the unseen go
            if (r.boolean()) if (ix.findFolder(ix.findFolder(0, "top") orelse 0, "d1")) |d| ix.unstamp(d, gen);
            const folders = ix.folders.live;
            var d: Drop = .{};
            var i: usize = 0;
            while (i < model.count()) {
                const path = model.keys()[i];
                const cut = std.mem.lastIndexOfScalar(u8, path, '/').?;
                const folder = ix.findFolder(ix.findFolder(0, "top").?, path[7..cut]).?;
                const f = ix.files.at(ix.findFile(folder, path[cut + 1 ..]).?);
                if (f.seen == gen and ix.folders.at(folder).stamp == gen) {
                    i += 1;
                    continue;
                }
                model.swapRemoveAt(i);
                ga.free(path);
            }
            const before = ix.files.live;
            ix.forgetUnseen(gen, &d);
            try testing.expectEqual(before - ix.files.live, d.n);
            try testing.expect(ix.folders.live <= folders);
            try check(&ix, &model, ga);
        }
        if (r.uintLessThan(u32, 5) == 0) {
            ix.rebuild() catch {};
            try check(&ix, &model, ga);
        }
    }
    gen += 1;
    ix.folders.at(0).stamp = gen;
    var d: Drop = .{};
    ix.forgetUnseen(gen, &d);
    try testing.expectEqual(@as(u32, 0), ix.files.live);
    try testing.expectEqual(@as(u32, 0), ix.chunks.live);
    try testing.expectEqual(@as(u32, 1), ix.folders.live);
    try testing.expectEqual(@as(u32, 0), ix.by_cid.count);
    try testing.expectEqual(@as(u32, 0), ix.by_file.count);
    for (0..ix.by_cid.len) |i| try testing.expectEqual(none, ix.by_cid.at(@intCast(i)).*);
}

test "file index: against a plain model" {
    for (0..6) |seed| try run(seed, testing.allocator, null);
}

test "file index: out of memory at any point" {
    for (100..106) |seed| {
        var f = testing.FailingAllocator.init(testing.allocator, .{});
        try run(seed, f.allocator(), &f);
        try testing.expect(f.has_induced_failure);
    }
}

test "file index: pages, names and heads come back after a share shrinks" {
    var guard: Guard = .{};
    var ix = try FileIndex.init(testing.allocator, &guard, "/r");
    defer ix.deinit();
    ix.folders.at(0).stamp = 2;
    for (0..30_000) |i| {
        var nb: [24]u8 = undefined;
        const c = cidOf(i);
        _ = try ix.setFile(0, try std.fmt.bufPrint(&nb, "n{d}", .{i}), 1, &c, if (i % 50 == 0) 2 else 1, &.{.{ .cid = c, .offset = 0, .len = 9 }});
    }
    const pages = ix.files.pages.items.len;
    var d: Drop = .{};
    ix.forgetUnseen(2, &d);
    try testing.expectEqual(@as(u32, 600), ix.files.live);
    try testing.expect(ix.files.pages.items.len * 20 < pages);
    try testing.expect(ix.by_cid.len <= 2 * 600);
    var buf: [100]u8 = undefined;
    try testing.expectEqualStrings("/r/n50", ix.locate(ix.firstPlace(&cidOf(50)), &buf).?.path);
}
test "file index: readers always find a file that stays, while others change and it is rebuilt" {
    var guard: Guard = .{};
    var ix = try FileIndex.init(std.heap.smp_allocator, &guard, "/r");
    defer ix.deinit();
    const keep = try ix.addFolder(0, "keep");
    for (0..500) |i| {
        var nb: [24]u8 = undefined;
        const c = cidOf(i);
        _ = try ix.setFile(keep, try std.fmt.bufPrint(&nb, "{d}", .{i}), i, &c, 1, &.{.{ .cid = c, .offset = 0, .len = 7 }});
    }
    const Reader = struct {
        fn go(p: *FileIndex, g: *Guard, stop: *std.atomic.Value(bool), bad: *std.atomic.Value(u32), reads: *std.atomic.Value(u32)) void {
            var i: u64 = 0;
            while (!stop.load(.acquire)) : (i += 1) {
                const n = i % 500;
                var buf: [200]u8 = undefined;
                var wb: [40]u8 = undefined;
                const want = std.fmt.bufPrint(&wb, "/r/keep/{d}", .{n}) catch unreachable;
                const cid = cidOf(n);
                g.mutex.lock();
                var found = false;
                var k = p.firstPlace(&cid);
                while (k != none) : (k = p.nextPlace(k)) found = found or std.mem.eql(u8, p.locate(k, &buf).?.path, want);
                g.mutex.unlock();
                if (!found) _ = bad.fetchAdd(1, .monotonic);
                _ = reads.fetchAdd(1, .monotonic);
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var bad: std.atomic.Value(u32) = .init(0);
    var reads: std.atomic.Value(u32) = .init(0);
    var threads: [3]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Reader.go, .{ &ix, &guard, &stop, &bad, &reads });
    const other = try ix.addFolder(0, "other");
    for (1..6) |round| {
        const gen: u32 = @intCast(round);
        for ([_]u32{ 0, ix.findFolder(0, "keep").?, ix.findFolder(0, "other") orelse other }) |f| ix.folders.at(f).stamp = gen;
        const o = ix.findFolder(0, "other").?;
        for (0..600) |i| {
            var nb: [24]u8 = undefined;
            var leaves: [3]Leaf = undefined;
            for (&leaves, 0..) |*l, j| l.* = .{ .cid = cidOf((i + round * 31 + j) % 900), .offset = j, .len = 1 };
            _ = try ix.setFile(o, try std.fmt.bufPrint(&nb, "{d}", .{i + round % 2 * 300}), round, &cidOf(i + 5000), gen, leaves[0 .. 1 + i % 3]);
        }
        const k = ix.findFolder(0, "keep").?;
        for (0..500) |i| {
            var nb: [24]u8 = undefined;
            ix.files.at(ix.findFile(k, try std.fmt.bufPrint(&nb, "{d}", .{i})).?).seen = gen;
        }
        var d: Drop = .{};
        ix.forgetUnseen(gen, &d);
        try ix.rebuild();
    }
    stop.store(true, .release);
    for (threads) |th| th.join();
    try testing.expectEqual(@as(u32, 0), bad.load(.monotonic));
    try testing.expect(reads.load(.monotonic) > 100);
}

test "file index: a file of one chunk many times over survives a rebuild" {
    var guard: Guard = .{};
    var ix = try FileIndex.init(testing.allocator, &guard, "/r");
    defer ix.deinit();
    var leaves: [3000]Leaf = undefined;
    for (&leaves, 0..) |*l, i| l.* = .{ .cid = cidOf(1), .offset = i * 10, .len = 10 };
    _ = try ix.setFile(0, "image", 1, &cidOf(2), 1, &leaves);
    try testing.expectEqual(@as(u32, 1), ix.chunks.live);
    try ix.rebuild();
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("/r/image", ix.locate(ix.firstPlace(&cidOf(1)), &buf).?.path);
    try testing.expect(!ix.has(&cidOf(2)));
}

test "file index: a stat hash never changes" {
    // It is on disk: another value would hash every shared file again.
    try testing.expectEqual(@as(u64, 9592548813326215153), statHash(1, 2, -3, 4));
}

test "file index: paths, and what is refused" {
    var guard: Guard = .{};
    var ix = try FileIndex.init(testing.allocator, &guard, "/r");
    defer ix.deinit();
    try testing.expectEqualStrings("a/b", ix.below("/r/a/b").?);
    try testing.expectEqualStrings("", ix.below("/r").?);
    try testing.expectEqual(null, ix.below("/rest/a"));
    const deep = try ix.makeFolder("a/b");
    try testing.expectEqual(deep, ix.folderAt("a/b").?);
    try testing.expectError(error.InvalidName, ix.makeFolder("a/.."));
    const c = cidOf(1);
    const long: [255]u8 = @splat('n');
    const id = try ix.setFile(deep, &long, 1, &c, 1, &.{.{ .cid = c, .offset = 0, .len = 5 }});
    var buf: [262]u8 = undefined;
    try testing.expectEqualStrings("/r/a/b/" ++ long, ix.locate(ix.firstPlace(&c), &buf).?.path);
    try testing.expectEqual(null, ix.locate(ix.firstPlace(&c), buf[0..261]));
    // Past what a chunk record holds: refused, and what was there stays.
    const two = [_]Leaf{ .{ .cid = cidOf(2), .offset = 0, .len = 5 }, .{ .cid = cidOf(4), .offset = 9 << 40, .len = 5 } };
    try testing.expectError(error.FileTooBig, ix.setFile(deep, &long, 2, &cidOf(5), 1, &two));
    try testing.expect(ix.has(&c) and !ix.has(&cidOf(2)));
    try testing.expectEqual(@as(u64, 1), ix.files.at(id).stat);
}
