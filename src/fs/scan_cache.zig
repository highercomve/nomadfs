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
//! the end (a crash mid-write) is ignored and overwritten. The file is
//! rewritten without stale records once they outnumber the live ones.
//!
//!   folder: [u8 3][u16 len][path below the shared folder]
//!           the records after it are of files in there
//!   put:    [u8 1][u8 len][name][u64 stat hash][cid: 32]
//!   drop:   [u8 2][u8 len][name]
//!
//! Integers are little-endian. Until 0.8.4 there was one file for all folders,
//! with full paths: read once more, by the first scan of each folder.

const std = @import("std");
const file_index = @import("file_index.zig");
const FileIndex = file_index.FileIndex;
const Cid = file_index.Cid;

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

pub const ScanCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The store directory (not owned).
    dir: std.Io.Dir,
    name: [name_len]u8,
    file: std.Io.File,
    /// Where the next record goes.
    end: u64,
    /// Puts and drops in the file, live or not (compaction trigger).
    records: u64,
    /// Records not yet written (flush).
    pending: std.ArrayList(u8) = .empty,
    /// The folder the last pending record is in; each flush starts anew.
    folder: u32 = file_index.none,

    /// Opens (or starts) the cache of the folder `ix` is of, and adds the
    /// files in it to `ix`, as seen by no scan and with their leaves unknown.
    /// `cancel` ends it with error.ScanCancelled; doing it again is fine.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, ix: *FileIndex, cancel: ?*const std.atomic.Value(bool)) !ScanCache {
        var self: ScanCache = .{ .allocator = allocator, .io = io, .dir = dir, .name = nameOf(ix.root), .file = undefined, .end = 0, .records = 0 };
        var load: Load = .{ .allocator = allocator, .ix = ix, .cancel = cancel };
        defer load.last_dir.deinit(allocator);
        if (dir.openFile(io, &self.name, .{ .mode = .read_write })) |file| {
            self.file = file;
            errdefer file.close(io);
            if (try load.replay(io, file, header, Load.record)) |end| {
                // A torn record would be read again after a shorter one is
                // written over it.
                try file.setLength(io, end);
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
        self.file.close(self.io);
    }

    pub fn put(self: *ScanCache, ix: *const FileIndex, folder: u32, name: []const u8, stat: u64, cid: *const Cid) !void {
        try self.enter(ix, folder);
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 2 + name.len + 8 + cid.len);
        w.appendSliceAssumeCapacity(&.{ tag_put, @intCast(name.len) });
        w.appendSliceAssumeCapacity(name);
        std.mem.writeInt(u64, w.addManyAsArrayAssumeCapacity(8), stat, .little);
        w.appendSliceAssumeCapacity(cid);
        self.records += 1;
        if (w.items.len >= piece) try self.flush();
    }

    pub fn drop(self: *ScanCache, ix: *const FileIndex, folder: u32, name: []const u8) !void {
        try self.enter(ix, folder);
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 2 + name.len);
        w.appendSliceAssumeCapacity(&.{ tag_drop, @intCast(name.len) });
        w.appendSliceAssumeCapacity(name);
        self.records += 1;
        if (w.items.len >= piece) try self.flush();
    }

    fn enter(self: *ScanCache, ix: *const FileIndex, folder: u32) !void {
        if (self.folder == folder) return;
        const len = std.math.cast(u16, ix.folderLen(folder)) orelse return error.NameTooLong;
        const w = &self.pending;
        try w.ensureUnusedCapacity(self.allocator, 3 + @as(usize, len));
        w.appendAssumeCapacity(tag_folder);
        std.mem.writeInt(u16, w.addManyAsArrayAssumeCapacity(2), len, .little);
        ix.writeFolder(folder, w.addManyAsSliceAssumeCapacity(len));
        self.folder = folder;
    }

    /// Writes the records added since the last flush. Those that cannot be
    /// written are lost: their files are hashed again after a restart.
    pub fn flush(self: *ScanCache) !void {
        self.folder = file_index.none;
        if (self.pending.items.len == 0) return;
        defer self.pending.clearRetainingCapacity();
        try self.file.writePositionalAll(self.io, self.pending.items, self.end);
        self.end += self.pending.items.len;
    }

    /// Ends a scan: writes what is left, and the whole file anew when stale
    /// records outnumber the files enough.
    pub fn save(self: *ScanCache, ix: *const FileIndex) !void {
        defer self.pending.clearAndFree(self.allocator);
        try self.flush();
        if (self.records <= 2 * @as(u64, ix.files.live) + 1024) return;
        const before = self.file;
        try self.write(ix);
        before.close(self.io);
    }

    /// Writes a new file with what `ix` has, and swaps it in.
    fn write(self: *ScanCache, ix: *const FileIndex) !void {
        const tmp_name = self.name ++ ".tmp".*;
        var out: ScanCache = .{ .allocator = self.allocator, .io = self.io, .dir = self.dir, .name = self.name, .file = undefined, .end = 0, .records = 0 };
        defer out.pending.deinit(self.allocator);
        out.file = try self.dir.createFile(self.io, &tmp_name, .{ .truncate = true });
        {
            defer out.file.close(self.io);
            try out.pending.appendSlice(self.allocator, header);
            for (0..ix.files.len) |i| {
                const id: u32 = @intCast(i);
                if (!ix.files.isLive(id)) continue;
                const f = ix.files.at(id);
                out.put(ix, f.folder, ix.files.nameOf(id), f.stat, &f.cid) catch |err| if (err != error.NameTooLong) return err;
            }
            try out.flush();
        }
        try self.dir.rename(&tmp_name, self.dir, &self.name, self.io);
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
    folder: ?u32 = 0,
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
        if (data[0] == tag_folder) {
            const end = 3 + @as(usize, std.mem.readInt(u16, data[1..3], .little));
            if (data.len < end) return null;
            self.folder = self.ix.makeFolder(data[3..end]) catch |err| if (err == error.InvalidName) null else return err;
            return end;
        }
        const end = 2 + @as(usize, data[1]);
        if (data.len < end or end == 2) return null;
        const name = data[2..end];
        switch (data[0]) {
            tag_drop => {
                self.records += 1;
                if (self.folder) |folder| if (self.ix.findFile(folder, name)) |id| self.ix.removeFile(id);
                return end;
            },
            tag_put => {
                if (data.len < end + 40) return null;
                self.records += 1;
                if (self.folder) |folder|
                    _ = try self.ix.setFile(folder, name, std.mem.readInt(u64, data[end..][0..8], .little), data[end + 8 ..][0..32], 0, &.{});
                return end + 40;
            },
            else => return null,
        }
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
        if (!std.mem.eql(u8, dir, self.last_dir.items)) {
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
        const stat = file_index.statHash(
            std.mem.readInt(u64, f[0..8], .little),
            std.mem.readInt(i64, f[8..16], .little),
            std.mem.readInt(i64, f[16..24], .little),
            std.mem.readInt(u64, f[24..32], .little),
        );
        _ = try self.ix.setFile(folder, name, stat, f[32..64], 0, &.{});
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
    _ = try ix.setFile(folder, name, stat, &testCid, 1, &.{});
    try cache.put(ix, folder, name, stat, &testCid);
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
        try cache.drop(&ix, ix.folderAt("x/y").?, "b");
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
        try cache.drop(&ix, folder, file);
        ix.removeFile(ix.findFile(folder, file).?);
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
        try testing.expectEqual(@as(u32, 2), ix.files.live);
        try Fixture.expect(&ix, "", "a", file_index.statHash(5, 20, 30, 40));
        try Fixture.expect(&ix, "x/y", "b", file_index.statHash(2, 20, 30, 40));
        // The second time from its own file.
        if (round == 0) try t.tmp.dir.deleteFile(testing.io, old_name);
    }
}
