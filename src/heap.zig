//! The heap NomadFS allocates from, picked in this one place for the CLI,
//! the app and the mobile library.
//!
//! Desktop, servers and iOS: zigward (https://github.com/highercomve/zigward).
//! It stops the program at a double free, a free with a wrong pointer or
//! length, a write past the end and most writes after a free, in release
//! builds too, instead of carrying on with damaged memory.
//!
//! Android: the system's malloc, the heap the rest of the app's process
//! uses; it checks frees as well and gives memory back when Android asks.
//! 32-bit targets, which zigward doesn't support: std's.
//!
//! In the app this is the same heap as Oriel's `oriel.gpa`
//! (nomadfs-gui/build.zig hands the core Oriel's zigward).

const std = @import("std");
const builtin = @import("builtin");

/// Whether `gpa` is zigward. build.zig adds the import by the same rule.
pub const checked = !builtin.abi.isAndroid() and @bitSizeOf(usize) == 64;

pub const gpa: std.mem.Allocator = if (checked)
    @import("zigward").Ward(.{}).allocator
else if (builtin.link_libc)
    std.heap.c_allocator
else
    std.heap.smp_allocator;

/// The allocator for a program's main: `gpa`, except in Debug builds, where
/// std's own debug allocator (`init.gpa`) also lists leaks on exit.
pub fn forMain(init_gpa: std.mem.Allocator) std.mem.Allocator {
    return if (builtin.mode == .Debug) init_gpa else gpa;
}

test "heap: allocates, grows and frees across threads" {
    const Worker = struct {
        fn run(failed: *std.atomic.Value(bool)) void {
            work() catch failed.store(true, .release);
        }
        fn work() !void {
            var list: std.ArrayList([]u8) = .empty;
            defer {
                for (list.items) |bytes| gpa.free(bytes);
                list.deinit(gpa);
            }
            for (1..200) |i| {
                const bytes = try gpa.alloc(u8, i * 37);
                @memset(bytes, @truncate(i));
                try list.append(gpa, bytes);
            }
            for (list.items, 1..) |bytes, i| {
                try std.testing.expect(std.mem.allEqual(u8, bytes, @truncate(i)));
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{&failed});
        started += 1;
    }
    for (threads[0..started]) |t| t.join();
    started = 0;
    try std.testing.expect(!failed.load(.acquire));
}
