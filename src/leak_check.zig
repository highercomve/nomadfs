//! The command line node for `zig build leak-check`: the same `main`, on a
//! heap that remembers where each allocation was made. When `main` returns it
//! prints what was never freed and exits with 1. Commands that end the
//! process themselves (`std.process.exit`) aren't checked.
//!
//! While it runs it prints how many allocations are live, so
//! scripts/leak-check.sh also sees memory that grows but is freed at the end.

const std = @import("std");
const nomadfs = @import("nomadfs");
const app = @import("main.zig");

/// Read by src/heap.zig.
pub const track_leaks = true;

pub fn main(init: std.process.Init) !void {
    comptime std.debug.assert(nomadfs.heap.tracks_leaks);
    const counter = try std.Thread.spawn(.{}, printLive, .{});
    const result = app.main(init);
    done.store(true, .release);
    counter.join();
    const leaked = nomadfs.heap.reportLeaks();
    std.debug.print("leak-check: {d} allocations leaked\n", .{leaked});
    try result;
    if (leaked != 0) std.process.exit(1);
}

var done: std.atomic.Value(bool) = .init(false);

fn printLive() void {
    while (!done.load(.acquire)) {
        std.debug.print("leak-check: {d} live\n", .{nomadfs.heap.liveCount()});
        nomadfs.sync.sleep(500 * std.time.ns_per_ms);
    }
}
