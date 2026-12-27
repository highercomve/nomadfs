//! What the scanner learned about a shared folder's files, kept on disk: what
//! the file system said of each (file_index.statHash) and its root CID. A
//! restart then re-reads only files that changed; a large share (a media disk)
//! is otherwise hashed again on every start. The files' leaves are not
//! recorded: the parent blocks in the store already list them (scan.zig
//! rebuilds them from there).
//!
//! One file per shared folder in the store directory, named after the folder's
//! path; it stays when the folder is no longer shared, so that sharing it
//! again costs nothing. A header, then records appended as files are scanned.
//! The last record for a file wins; a drop record forgets it. A torn record at
//! the end (a crash mid-write) is ignored and overwritten, and so is one whose
//! checksum is wrong: its file is hashed again. The file is rewritten without
//! stale records once they outnumber the live ones.
//!
//!   folder: [u8 3][u16 len][path below the shared folder][sum]
//!           the records after it are of files in there
//!   put:    [u8 1][u8 len][name][u64 stat hash][u32 whole][cid: 32][sum]
//!           whole: the file's length if it is one chunk, else 0
//!   drop:   [u8 2][u8 len][name][sum]
//!   sum:    [u32] of the record, and of the folder it is in
//!
//! Integers are little-endian. Until 0.8.4 there was one file for all folders,
//! with full paths: read once more, by the first scan of each folder.

const std = @import("std");
const file_index = @import("file_index.zig");
const FileIndex = file_index.FileIndex;
const Cid = file_index.Cid;
const chunk_params = @import("../storage/mod.zig").dag.builder.chunk_params;

pub const old_name = "scan-cache";
const old_header = "NOMADFS-SCAN-CACHE-2\n";
const header = "NOMADFS-SCAN-CACHE-3\n";
const tag_put: u8 = 1;
const tag_drop: u8 = 2;
const tag_folder: u8 = 3;
/// Longest record, of either format: an old put with the longest path.
const max_record = 1 + 2 + std.math.maxInt(u16) + 8 + 8 + 8 + 8 + 32;
/// How much is read or written at once (records may straddle reads).
const piece = 1024 * 1024;
const name_len = old_name.len + 1 + 16;
/// Of a put, after the name.
const put_len = 8 + 4 + 32;
const sum_len = 4;

fn sumOf(folder_sum: u32, record: []const u8) u32 {
    return @truncate(std.hash.XxHash64.hash(folder_sum, record));
}

pub const ScanCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The store directory (not owned).
    dir: std.Io.Dir,
    name: [name_len]u8,
    /// Null when it can't be written any more: records are then dropped.
    file: ?std.Io.File = null,
    /// Where the next record goes.
    end: u64,
    /// Puts and drops in the file, live or not (compaction trigger).
    records: u64,
    /// Records not yet written (flush).
    pending: std.ArrayList(u8) = .empty,
    /// The folder the last pending record is in; each flush starts anew.
    folder: u32 = file_index.none,
    folder_sum: u32 = 0,

    /// Starts a cache with what `ix` has, which a scan has filled.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, ix: *const FileIndex) !ScanCache {
        var self: ScanCache = .{ .allocator = allocator, .io = io, .dir = dir, .name = nameOf(ix.root), .end = 0, .records = 0 };
        try self.write(ix);
        return self;
    }

    /// Opens (or starts) the cache of the folder `ix` is of, and adds the
    /// files in it to `ix`, as seen by no scan; where the chunks of those that
    /// have several are is not known. `cancel` ends it with
    /// error.ScanCancelled; doing it again is fine.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, ix: *FileIndex, cancel: ?*const std.atomic.Value(bool)) !ScanCache {
        var self: ScanCache = .{ .allocator = allocator, .io = io, .dir = dir, .name = nameOf(ix.root), .end = 0, .records = 0 };
        var load: Load = .{ .allocator = allocator, .ix = ix, .cancel = cancel };
        defer load.last_dir.deinit(allocator);
        if (dir.openFile(io, &self.name, .{ .mode = .read_write })) |file| {
            errdefer file.close(io);
            if (try load.replay(io, file, header, Load.record)) |end| {
                // A torn record would be read again after a shorter one is
                // written over it.
                try file.setLength(io, end);
                self.file = file;
                self.end = end;
                self.records = load.records;
                return self;
            }
            file.close(io); // not ours: start over
        } else |err| if (err != error.FileNotFound) return err;

        if (dir.openFile(io, old_name, .{})) |file| {
            defer file.close(io);
            _ = try load.replay(io, file, old_header, Load.oldRecord);
        } else |err| if (err != error.FileNotFound) return err;
        try self.write(ix);
        return self;
    }

    fn nameOf(root: []const u8) [name_len]u8 {
        var hash: Cid = undefined;
        std.crypto.hash.sha2.Sha256.hash(root, &hash, .{});
        return (old_name ++ "-").* ++ std.fmt.bytesToHex(hash[0..8].*, .lower);
    }

    /// What isn't written yet is lost.
    pub fn close(self: *ScanCache) void {
        self.pending.deinit(self.allocator);
        if (self.file) |file| file.close(self.io);
    }

    /// Records what `ix` has of a file.
    pub fn put(self: *ScanCache, ix: *const FileIndex, id: u32) !void {
        const f = ix.files.at(id);
        const name = ix.files.nameOf(id);
        try self.enter(ix, f.folder);
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 2 + name.len + put_len + sum_len);
        const start = w.items.len;
        w.appendSliceAssumeCapacity(&.{ tag_put, @intCast(name.len) });
        w.appendSliceAssumeCapacity(name);
        std.mem.writeInt(u64, w.addManyAsArrayAssumeCapacity(8), f.stat, .little);
        std.mem.writeInt(u32, w.addManyAsArrayAssumeCapacity(4), ix.wholeLen(id), .little);
        w.appendSliceAssumeCapacity(&f.cid);
        try self.finish(start);
    }

    pub fn drop(self: *ScanCache, ix: *const FileIndex, id: u32) !void {
        const name = ix.files.nameOf(id);
        try self.enter(ix, ix.files.at(id).folder);
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 2 + name.len + sum_len);
        const start = w.items.len;
        w.appendSliceAssumeCapacity(&.{ tag_drop, @intCast(name.len) });
        w.appendSliceAssumeCapacity(name);
        try self.finish(start);
    }

    fn finish(self: *ScanCache, start: usize) !void {
        const w = &self.pending;
        const sum = sumOf(self.folder_sum, w.items[start..]);
        std.mem.writeInt(u32, w.addManyAsArrayAssumeCapacity(sum_len), sum, .little);
        self.records += 1;
        if (w.items.len >= piece) try self.flush();
    }

    fn enter(self: *ScanCache, ix: *const FileIndex, folder: u32) !void {
        if (self.folder == folder) return;
        const len = std.math.cast(u16, ix.folderLen(folder)) orelse return error.NameTooLong;
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 3 + @as(usize, len) + sum_len);
        const start = w.items.len;
        w.appendAssumeCapacity(tag_folder);
        std.mem.writeInt(u16, w.addManyAsArrayAssumeCapacity(2), len, .little);
        ix.writeFolder(folder, w.addManyAsSliceAssumeCapacity(len));
        self.folder_sum = sumOf(0, w.items[start..]);
        std.mem.writeInt(u32, w.addManyAsArrayAssumeCapacity(sum_len), self.folder_sum, .little);
        self.folder = folder;
    }

    /// Writes the records added since the last flush. Those that cannot be
    /// written are lost: their files are hashed again after a restart.
    pub fn flush(self: *ScanCache) !void {
        self.folder = file_index.none;
        if (self.pending.items.len == 0) return;
        defer self.pending.clearRetainingCapacity();
        const file = self.file orelse return;
        // Part of it may be there: gone, or shorter records written over it
        // later would leave its end to be read as records.
        errdefer file.setLength(self.io, self.end) catch {
            file.close(self.io);
            self.file = null;
        };
        try file.writePositionalAll(self.io, self.pending.items, self.end);
        self.end += self.pending.items.len;
    }

    /// Ends a scan: writes what is left, and the whole file anew when stale
    /// records outnumber the files enough.
    pub fn save(self: *ScanCache, ix: *const FileIndex) !void {
        defer self.pending.clearAndFree(self.allocator);
        try self.flush();
        if (self.records <= 2 * @as(u64, ix.files.live) + 1024) return;
        try self.write(ix);
    }

    /// Writes a new file with what `ix` has, and swaps it in.
    fn write(self: *ScanCache, ix: *const FileIndex) !void {
        const tmp_name = self.name ++ ".tmp".*;
        var out: ScanCache = .{ .allocator = self.allocator, .io = self.io, .dir = self.dir, .name = self.name, .end = 0, .records = 0 };
        defer out.pending.deinit(self.allocator);
        {
            out.file = try self.dir.createFile(self.io, &tmp_name, .{ .truncate = true });
            // flush may have closed it.
            defer if (out.file) |file| file.close(self.io);
            try out.pending.appendSlice(self.allocator, header);
            for (0..ix.files.len) |i| {
                const id: u32 = @intCast(i);
                if (!ix.files.isLive(id)) continue;
                out.put(ix, id) catch |err| if (err != error.NameTooLong) return err;
            }
            try out.flush();
        }
        // Windows does not replace a file that is open.
        const had = self.file != null;
        if (self.file) |file| file.close(self.io);
        self.file = null;
        self.dir.rename(&tmp_name, self.dir, &self.name, self.io) catch |err| {
            // If flush gave it up, it stays that way.
            if (had) self.file = self.dir.openFile(self.io, &self.name, .{ .mode = .read_write }) catch null;
            return err;
        };
        self.file = try self.dir.openFile(self.io, &self.name, .{ .mode = .read_write });
        self.end = out.end;
        self.records = out.records;
    }
};

const Load = struct {
    allocator: std.mem.Allocator,
    ix: *FileIndex,
    cancel: ?*const std.atomic.Value(bool),
    records: u64 = 0,
    /// Where the next records' files are; null: nowhere they can be shared.
    folder: ?u32 = null,
    folder_sum: u32 = 0,
    /// The folder of the last old record: most have the same as the one before.
    last_dir: std.ArrayList(u8) = .empty,

    /// Hands `take` each record of `file`, in order, until the end or a torn
    /// or unknown one. Returns where that is, or null if the file does not
    /// start with `head`. `take` returns the record's length, null for torn.
    fn replay(self: *Load, io: std.Io, file: std.Io.File, comptime head: []const u8, comptime take: fn (*Load, []const u8) anyerror!?usize) !?u64 {
        // In pieces: a big share's cache is over a hundred MB.
        const buf = try self.allocator.alloc(u8, piece + max_record);
        defer self.allocator.free(buf);
        var have: usize = try file.readPositionalAll(io, buf, 0);
        if (!std.mem.startsWith(u8, buf[0..have], head)) return null;
        // `buf[at..have]` is the file from `pos` on.
        var pos: u64 = head.len;
        var at: usize = head.len;
        while (true) {
            if (have - at < max_record and have == buf.len) {
                std.mem.copyForwards(u8, buf, buf[at..have]);
                have -= at;
                at = 0;
                have += try file.readPositionalAll(io, buf[have..], pos + have);
            }
            if (self.cancel) |c| if (c.load(.acquire)) return error.ScanCancelled;
            const len = try take(self, buf[at..have]) orelse return pos;
            pos += len;
            at += len;
        }
    }

    fn record(self: *Load, data: []const u8) !?usize {
        if (data.len < 3) return null;
        const name_end = 2 + @as(usize, data[1]);
        const end = switch (data[0]) {
            tag_folder => 3 + @as(usize, std.mem.readInt(u16, data[1..3], .little)),
            tag_put => name_end + put_len,
            tag_drop => name_end,
            else => return null,
        };
        if (data.len < end + sum_len) return null;
        const len = end + sum_len;
        if (data[0] == tag_folder) {
            self.folder = null;
            self.folder_sum = sumOf(0, data[0..end]);
            if (self.folder_sum != std.mem.readInt(u32, data[end..][0..sum_len], .little)) return len;
            self.folder = self.ix.makeFolder(data[3..end]) catch |err| if (err == error.InvalidName) null else return err;
            return len;
        }
        self.records += 1;
        const folder = self.folder orelse return len;
        if (sumOf(self.folder_sum, data[0..end]) != std.mem.readInt(u32, data[end..][0..sum_len], .little)) return len;
        const name = data[2..name_end];
        if (name.len == 0) return len;
        if (data[0] == tag_drop) {
            if (self.ix.findFile(folder, name)) |id| self.ix.removeFile(id);
            return len;
        }
        const f = data[name_end..][0..put_len];
        try self.add(folder, name, std.mem.readInt(u64, f[0..8], .little), std.mem.readInt(u32, f[8..12], .little), f[12..44]);
        return len;
    }

    fn add(self: *Load, folder: u32, name: []const u8, stat: u64, whole: u32, cid: *const Cid) !void {
        const leaf = [1]file_index.Leaf{.{ .cid = cid.*, .offset = 0, .len = whole }};
        _ = try self.ix.setFile(folder, name, stat, cid, 0, leaf[0..@intFromBool(whole > 0)]);
    }

    /// The format until 0.8.4:
    ///   put:  [u8 1][u16 len][path][u64 size][i64 mtime_ns][i64 ctime_ns][u64 inode][cid: 32]
    ///   drop: [u8 2][u16 len][path]
    fn oldRecord(self: *Load, data: []const u8) !?usize {
        if (data.len < 3) return null;
        const end = 3 + @as(usize, std.mem.readInt(u16, data[1..3], .little));
        if (data.len < end or end == 3) return null;
        const len = switch (data[0]) {
            tag_put => end + 64,
            tag_drop => end,
            else => return null,
        };
        if (data.len < len) return null;
        const path = self.ix.below(data[3..end]) orelse return len;
        const name = std.fs.path.basename(path);
        const dir = std.fs.path.dirname(path) orelse "";
        if (self.folder == null or !std.mem.eql(u8, dir, self.last_dir.items)) {
            self.folder = self.ix.makeFolder(dir) catch |err| if (err == error.InvalidName) null else return err;
            self.last_dir.clearRetainingCapacity();
            try self.last_dir.appendSlice(self.allocator, dir);
        }
        const folder = self.folder orelse return len;
        if (name.len == 0 or name.len > 255) return len;
        if (data[0] == tag_drop) {
            if (self.ix.findFile(folder, name)) |id| self.ix.removeFile(id);
            return len;
        }
        const f = data[end..][0..64];
        const size = std.mem.readInt(u64, f[0..8], .little);
        const stat = file_index.statHash(
            size,
            std.mem.readInt(i64, f[8..16], .little),
            std.mem.readInt(i64, f[16..24], .little),
            std.mem.readInt(u64, f[24..32], .little),
        );
        // A bigger one may have several chunks: the scan looks.
        try self.add(folder, name, stat, if (size <= chunk_params.min_size) @intCast(size) else 0, f[32..64]);
        return len;
    }
};

const testing = std.testing;
const testCid: Cid = @splat(7);

const Fixture = struct {
    tmp: testing.TmpDir,
    guard: file_index.Guard = .{},
    root: []const u8 = "/share",

    fn load(self: *Fixture, ix: *FileIndex) !ScanCache {
        ix.* = try FileIndex.init(testing.allocator, &self.guard, self.root);
        errdefer ix.deinit();
        return ScanCache.open(testing.allocator, testing.io, self.tmp.dir, ix, null);
    }
    fn expect(ix: *const FileIndex, dir: []const u8, name: []const u8, stat: ?u64) !void {
        const folder = ix.folderAt(dir) orelse return testing.expectEqual(null, stat);
        const id = ix.findFile(folder, name) orelse return testing.expectEqual(null, stat);
        try testing.expectEqual(stat, ix.files.at(id).stat);
        try testing.expectEqual(@as(u32, 0), ix.files.at(id).seen);
    }
};

/// As the scanner does it.
fn add(cache: *ScanCache, ix: *FileIndex, dir: []const u8, name: []const u8, stat: u64) !void {
    const folder = try ix.makeFolder(dir);
    try cache.put(ix, try ix.setFile(folder, name, stat, &testCid, 1, &.{.{ .cid = testCid, .offset = 0, .len = 9 }}));
}

test "scan cache: records survive a reopen, last one wins, torn tail ignored" {
    var t: Fixture = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    var end: u64 = 0;
    var name: [name_len]u8 = undefined;
    {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        try add(&cache, &ix, "", "a", 1);
        try add(&cache, &ix, "x/y", "a", 2);
        try add(&cache, &ix, "x/y", "b", 3);
        try cache.flush();
        // A flush starts over: the folder is told again.
        try add(&cache, &ix, "x/y", "a", 4);
        try cache.drop(&ix, ix.findFile(ix.folderAt("x/y").?, "b").?);
        try cache.save(&ix);
        end = cache.end;
        name = cache.name;
    }
    {
        // A crash mid-record leaves a torn tail.
        var f = try t.tmp.dir.openFile(testing.io, &name, .{ .mode = .read_write });
        defer f.close(testing.io);
        try testing.expectEqual(end, (try f.stat(testing.io)).size);
        try f.writePositionalAll(testing.io, &.{ tag_put, 1, 'z', 0 }, end);
    }
    {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        try testing.expectEqual(end, cache.end);
        try testing.expectEqual(@as(u32, 2), ix.files.live);
        try Fixture.expect(&ix, "", "a", 1);
        try Fixture.expect(&ix, "x/y", "a", 4);
        try testing.expect(ix.has(&testCid) and ix.wholeLen(ix.findFile(0, "a").?) == 9);
        // Appends after the torn record replace it.
        try add(&cache, &ix, "", "c", 5);
        try cache.save(&ix);
    }
    var ix: FileIndex = undefined;
    var cache = try t.load(&ix);
    defer ix.deinit();
    defer cache.close();
    try testing.expectEqual(@as(u32, 3), ix.files.live);
    try Fixture.expect(&ix, "", "c", 5);
    // Another folder has its own.
    t.root = "/share/x";
    var other: FileIndex = undefined;
    var none = try t.load(&other);
    defer other.deinit();
    defer none.close();
    try testing.expectEqual(@as(u32, 0), other.files.live);
}

test "scan cache: one larger than a read loads whole, and is rewritten when mostly stale" {
    var t: Fixture = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    const count = 12_000; // some 3 MB, records straddling every read
    var name: [240]u8 = @splat('n');
    var full: u64 = 0;
    {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        for (0..count) |i| {
            _ = try std.fmt.bufPrint(&name, "{d:0>8}", .{i});
            try add(&cache, &ix, if (i % 1000 < 500) "one" else "two", name[0 .. 120 + i % 120], i);
        }
        try cache.save(&ix);
        full = cache.end;
        try testing.expect(full > 2 * piece);
    }
    var ix: FileIndex = undefined;
    var cache = try t.load(&ix);
    defer ix.deinit();
    defer cache.close();
    try testing.expectEqual(@as(u32, count), ix.files.live);
    try testing.expectEqual(@as(u64, count), cache.records);
    // All but ten go: a small file with those.
    for (0..count - 10) |i| {
        _ = try std.fmt.bufPrint(&name, "{d:0>8}", .{i});
        const folder = ix.folderAt(if (i % 1000 < 500) "one" else "two").?;
        const file = name[0 .. 120 + i % 120];
        const id = ix.findFile(folder, file).?;
        try cache.drop(&ix, id);
        ix.removeFile(id);
    }
    try cache.save(&ix);
    try testing.expectEqual(@as(u64, 10), cache.records);
    try testing.expect(cache.end < 10_000);
    var again: FileIndex = undefined;
    var reopened = try t.load(&again);
    defer again.deinit();
    defer reopened.close();
    try testing.expectEqual(@as(u32, 10), again.files.live);
    _ = try std.fmt.bufPrint(&name, "{d:0>8}", .{count - 1});
    try Fixture.expect(&again, "two", name[0 .. 120 + (count - 1) % 120], count - 1);
}

test "scan cache: the old file for all folders is read by each one's first scan" {
    var t: Fixture = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    {
        var f = try t.tmp.dir.createFile(testing.io, old_name, .{});
        defer f.close(testing.io);
        var w: std.ArrayList(u8) = .empty;
        defer w.deinit(testing.allocator);
        try w.appendSlice(testing.allocator, old_header);
        const Old = struct {
            fn record(list: *std.ArrayList(u8), tag: u8, path: []const u8, size: u64) !void {
                var n: [8]u8 = undefined;
                try list.append(testing.allocator, tag);
                std.mem.writeInt(u16, n[0..2], @intCast(path.len), .little);
                try list.appendSlice(testing.allocator, n[0..2]);
                try list.appendSlice(testing.allocator, path);
                if (tag == tag_drop) return;
                for ([_]u64{ size, 20, 30, 40 }) |v| {
                    std.mem.writeInt(u64, &n, v, .little);
                    try list.appendSlice(testing.allocator, &n);
                }
                try list.appendSlice(testing.allocator, &testCid);
            }
        };
        try Old.record(&w, tag_put, "/share/first", 6);
        try Old.record(&w, tag_put, "/share/a", 1);
        try Old.record(&w, tag_put, "/share/x/y/b", 2);
        try Old.record(&w, tag_put, "/shared/c", 3);
        try Old.record(&w, tag_put, "/share/x/y/gone", 4);
        try Old.record(&w, tag_put, "/share/a", 5);
        try Old.record(&w, tag_drop, "/share/x/y/gone", 0);
        try w.appendSlice(testing.allocator, &.{ tag_put, 9, 0, '/' }); // torn
        try f.writePositionalAll(testing.io, w.items, 0);
    }
    for (0..2) |round| {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        try testing.expectEqual(@as(u32, 3), ix.files.live);
        try Fixture.expect(&ix, "", "first", file_index.statHash(6, 20, 30, 40));
        try Fixture.expect(&ix, "", "a", file_index.statHash(5, 20, 30, 40));
        try Fixture.expect(&ix, "x/y", "b", file_index.statHash(2, 20, 30, 40));
        // The second time from its own file.
        if (round == 0) try t.tmp.dir.deleteFile(testing.io, old_name);
    }
}

test "scan cache: loading that was cancelled starts over" {
    var t: Fixture = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        try add(&cache, &ix, "one", "a", 1);
        try cache.save(&ix);
    }
    var ix = try FileIndex.init(testing.allocator, &t.guard, t.root);
    defer ix.deinit();
    var stop: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.ScanCancelled, ScanCache.open(testing.allocator, testing.io, t.tmp.dir, &ix, &stop));
    stop.store(false, .release);
    var cache = try ScanCache.open(testing.allocator, testing.io, t.tmp.dir, &ix, &stop);
    defer cache.close();
    try Fixture.expect(&ix, "one", "a", 1);
}

test "scan cache: a damaged record is left out, and never one of another folder" {
    var t: Fixture = .{ .tmp = testing.tmpDir(.{}) };
    defer t.tmp.cleanup();
    var name: [name_len]u8 = undefined;
    var end: usize = 0;
    {
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        try add(&cache, &ix, "one", "a", 1);
        try add(&cache, &ix, "two", "b", 2);
        try cache.save(&ix);
        name = cache.name;
        end = @intCast(cache.end);
    }
    var good: [256]u8 = undefined;
    try testing.expectEqual(end, (try t.tmp.dir.readFile(testing.io, &name, &good)).len);
    for (header.len..end) |i| {
        var bad = good;
        bad[i] ^= 1;
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = &name, .data = bad[0..end] });
        var ix: FileIndex = undefined;
        var cache = try t.load(&ix);
        defer ix.deinit();
        defer cache.close();
        // One of the two at most is lost with a byte of it, both only when a
        // length is wrong; what is there is right and where it was.
        for (0..ix.files.len) |n| {
            const id: u32 = @intCast(n);
            if (!ix.files.isLive(id)) continue;
            const first = std.mem.eql(u8, ix.files.nameOf(id), "a");
            try testing.expectEqual(ix.folderAt(if (first) "one" else "two").?, ix.files.at(id).folder);
            try testing.expectEqual(@as(u64, if (first) 1 else 2), ix.files.at(id).stat);
            try testing.expectEqual(testCid, ix.files.at(id).cid);
        }
        try testing.expect(ix.files.live < 2);
    }
}
