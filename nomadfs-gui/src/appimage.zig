//! Running from an AppImage. The app's own file is then served by a second
//! process (the AppImage runtime, a FUSE mount), and `systemctl stop` or a
//! logout ends both at once. The parts of the program not read from the file
//! yet can't be from then on, and running into one is a SIGBUS: the app would
//! crash while closing, before unmounting its folder. So it keeps itself in
//! memory whole.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Linux 5.14; std doesn't name it yet.
const madv_populate_read = 22;

pub fn keepInMemory() void {
    if (builtin.os.tag != .linux or comptime builtin.abi.isAndroid()) return;
    const appdir = std.mem.span(std.c.getenv("APPDIR") orelse return);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/proc/self/exe", &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or !runsFrom(buf[0..n], appdir)) return;
    std.posix.dl_iterate_phdr({}, error{Done}, holdProgram) catch {};
}

/// Whether the program `exe` is the AppImage's: its variables are inherited
/// by whatever an app started from one starts.
fn runsFrom(exe: []const u8, appdir: []const u8) bool {
    return appdir.len > 0 and std.mem.startsWith(u8, exe, appdir) and
        exe.len > appdir.len and exe[appdir.len] == '/';
}

/// The program comes first; the libraries after it are the system's.
fn holdProgram(info: *std.posix.dl_phdr_info, _: usize, _: void) error{Done}!void {
    for (info.phdr[0..info.phnum]) |ph| {
        if (ph.type != .LOAD) continue;
        // What comes from the file: not the zeroed memory after it.
        const start = std.mem.alignBackward(usize, info.addr + ph.vaddr, std.heap.pageSize());
        const len = info.addr + ph.vaddr + ph.filesz - start;
        // Locked, so it isn't dropped to be read again later. Over the limit
        // for that (RLIMIT_MEMLOCK), reading it now is the next best.
        const at: [*]const u8 = @ptrFromInt(start);
        if (linux.errno(linux.mlock(at, len)) == .SUCCESS) continue;
        _ = linux.madvise(@constCast(at), len, madv_populate_read);
    }
    return error.Done;
}

test "only the AppImage's own program is held" {
    try std.testing.expect(runsFrom("/tmp/.mount_a/usr/bin/nomadfs-gui", "/tmp/.mount_a"));
    try std.testing.expect(!runsFrom("/tmp/.mount_ab/usr/bin/nomadfs-gui", "/tmp/.mount_a"));
    try std.testing.expect(!runsFrom("/usr/bin/nomadfs-gui", "/tmp/.mount_a"));
    try std.testing.expect(!runsFrom("/usr/bin/nomadfs-gui", ""));
}
