const compat = @import("nomadfs").net.compat;
const std = @import("std");
const id = @import("nomadfs").net.id;
const kbucket = @import("nomadfs").net.discovery.kbucket;
const lookup = @import("nomadfs").net.discovery.lookup;

test "dht: iterative lookup state management" {
    std.debug.print("\n=== Running Test: dht: iterative lookup state management ===\n", .{});
    const allocator = std.testing.allocator;

    const target = id.NodeID{ .bytes = [_]u8{0xff} ** 32 };

    // Create some initial peers
    const p1 = kbucket.PeerInfo{
        .id = id.NodeID{ .bytes = [_]u8{0x10} ** 32 },
        .addresses = .{try compat.Address.parseIp("127.0.0.1", 9001)} ++ .{undefined} ** (kbucket.MAX_PEER_ADDRESSES - 1),
        .addrs_count = 1,
        .last_seen = 0,
    };
    const p2 = kbucket.PeerInfo{
        .id = id.NodeID{ .bytes = [_]u8{0x80} ** 32 },
        .addresses = .{try compat.Address.parseIp("127.0.0.1", 9002)} ++ .{undefined} ** (kbucket.MAX_PEER_ADDRESSES - 1),
        .addrs_count = 1,
        .last_seen = 0,
    };

    var state = try lookup.LookupState.init(allocator, target, &.{ p1, p2 });
    defer state.deinit();

    // 1. The closest first (0x80 is closer to 0xff than 0x10), each once
    try std.testing.expect(state.takeNext().?.id.eql(p2.id));
    try std.testing.expect(state.takeNext().?.id.eql(p1.id));

    // 2. Report a reply with an even closer peer
    const p3 = kbucket.PeerInfo{
        .id = id.NodeID{ .bytes = [_]u8{0xf0} ** 32 },
        .addresses = .{try compat.Address.parseIp("127.0.0.1", 9003)} ++ .{undefined} ** (kbucket.MAX_PEER_ADDRESSES - 1),
        .addrs_count = 1,
        .last_seen = 0,
    };
    try state.reportReply(p2.id, &.{p3});

    // p3 should now be at the top
    try std.testing.expect(state.best_peers.items[0].info.id.eql(p3.id));
    try std.testing.expect(state.best_peers.items[0].queried == false);

    // 3. It is next while p1 still hasn't answered: a slow peer holds up nobody
    try std.testing.expect(state.takeNext().?.id.eql(p3.id));
    try state.reportReply(p3.id, &.{p2}); // known already: not asked again

    // 4. Over once the last one answers or fails
    state.reportFailure(p1.id);
    try std.testing.expect(state.takeNext() == null);
}

test "dht: a stopped lookup asks nobody else" {
    const peer = kbucket.PeerInfo{ .id = .{ .bytes = [_]u8{0x10} ** 32 }, .last_seen = 0 };
    var state = try lookup.LookupState.init(std.testing.allocator, .{ .bytes = [_]u8{0xff} ** 32 }, &.{peer});
    defer state.deinit();
    state.stop();
    try std.testing.expect(state.takeNext() == null);
}

test "dht: a lookup out of memory ends and says so" {
    const peer = kbucket.PeerInfo{ .id = .{ .bytes = [_]u8{0x10} ** 32 }, .last_seen = 0 };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var state = try lookup.LookupState.init(failing.allocator(), .{ .bytes = [_]u8{0xff} ** 32 }, &.{peer});
    defer state.deinit();
    try std.testing.expect(state.takeNext() != null);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, state.reportReply(peer.id, &.{}));
    try std.testing.expect(state.takeNext() == null);
    try std.testing.expectEqual(error.OutOfMemory, state.failure.?);
}
