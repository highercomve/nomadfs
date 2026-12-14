const std = @import("std");

pub const State = enum { running, done, failed, canceled };
pub const Item = enum { file, folder };
pub const interrupted_message = "Interrupted: NomadFS stopped";

pub fn sameFolder(saved_inode: u64, kind: std.Io.File.Kind, inode: std.Io.File.INode) bool {
    return saved_inode != 0 and kind == .directory and inodeId(inode) == saved_inode;
}

pub const handle_identity_version = 1;

/// Only identities recorded from an open directory handle are trusted.
pub fn restoredInode(version: u32, inode: u64) u64 {
    return if (version == handle_identity_version) inode else 0;
}

pub fn inodeAfterRollback(inode: u64, cleanup_failed: bool) u64 {
    return if (cleanup_failed) inode else 0;
}

pub fn inodeAfterReservation(inode: u64, old_path: []const u8, reserved_path: []const u8) u64 {
    return if (std.mem.eql(u8, old_path, reserved_path)) 0 else inode;
}

pub const RemoveAction = enum { forget, delete, changed };

pub fn removeAction(state: State, item: Item, removing: bool, delete_file: bool, path_in_use: bool) !RemoveAction {
    if (state == .running) return error.StillRunning;
    if (removing) return error.RemovalInProgress;
    if (!delete_file or (item == .file and state != .done)) return .forget;
    if (path_in_use) return .changed;
    return .delete;
}

pub fn forgetAfterDelete(result: anyerror!void) bool {
    result catch |err| return err == error.FileNotFound or err == error.Changed;
    return true;
}

pub fn partialMessage(alloc: std.mem.Allocator, failed: u32, first: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{d} {s} couldn't be downloaded (first: {s})", .{
        failed, if (failed == 1) "item" else "items", first,
    });
}

test "folder removal matches only a known directory identity" {
    try std.testing.expect(sameFolder(42, .directory, 42));
    try std.testing.expect(!sameFolder(0, .directory, 42));
    try std.testing.expect(!sameFolder(42, .directory, 43));
    try std.testing.expect(!sameFolder(42, .sym_link, 42));
    try std.testing.expect(!sameFolder(42, .file, 42));
}

test "failed rollback keeps the partial folder eligible for deletion" {
    try std.testing.expect(sameFolder(inodeAfterRollback(42, true), .directory, 42));
    try std.testing.expect(!sameFolder(inodeAfterRollback(42, false), .directory, 42));
    try std.testing.expect(!sameFolder(inodeAfterRollback(0, true), .directory, 42));
}

test "restored history trusts only handle-derived identities" {
    try std.testing.expect(!sameFolder(restoredInode(0, 42), .directory, 42));
    try std.testing.expect(sameFolder(restoredInode(handle_identity_version, 42), .directory, 42));
    try std.testing.expect(!sameFolder(restoredInode(handle_identity_version + 1, 42), .directory, 42));
}

test "reserving a path invalidates an older identity even when the inode is reused" {
    try std.testing.expect(!sameFolder(inodeAfterReservation(42, "/saved/Trip", "/saved/Trip"), .directory, 42));
    try std.testing.expect(sameFolder(inodeAfterReservation(42, "/saved/Other", "/saved/Trip"), .directory, 42));
}

test "remove decisions protect running paths and keep failed disk deletes retryable" {
    try std.testing.expectError(error.StillRunning, removeAction(.running, .folder, false, false, false));
    try std.testing.expectError(error.RemovalInProgress, removeAction(.done, .folder, true, false, false));
    try std.testing.expectEqual(.changed, try removeAction(.failed, .folder, false, true, true));
    try std.testing.expectEqual(.delete, try removeAction(.failed, .folder, false, true, false));
    try std.testing.expectEqual(.delete, try removeAction(.done, .file, false, true, false));
    try std.testing.expectEqual(.forget, try removeAction(.failed, .file, false, true, false));
    try std.testing.expectEqual(.forget, try removeAction(.done, .folder, false, false, true));
    try std.testing.expect(forgetAfterDelete({}));
    try std.testing.expect(forgetAfterDelete(error.FileNotFound));
    try std.testing.expect(forgetAfterDelete(error.Changed));
    try std.testing.expect(!forgetAfterDelete(error.AccessDenied));
}

test "partial downloads report failed items with the right plural" {
    const alloc = std.testing.allocator;
    const one = try partialMessage(alloc, 1, "a folder was blocked");
    defer alloc.free(one);
    try std.testing.expectEqualStrings("1 item couldn't be downloaded (first: a folder was blocked)", one);
    const two = try partialMessage(alloc, 2, "source offline");
    defer alloc.free(two);
    try std.testing.expectEqualStrings("2 items couldn't be downloaded (first: source offline)", two);
}

/// A file's inode as a u64 on every OS: Windows reports a signed file index.
fn inodeId(inode: std.Io.File.INode) u64 {
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(std.Io.File.INode));
    const bits: Bits = @bitCast(inode);
    return if (@bitSizeOf(Bits) > 64) @truncate(bits) else bits;
}
