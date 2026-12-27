//! Dialing a device by several addresses at once: a dead one, or one where
//! something else answers, must not hold up the one that works.

const std = @import("std");
const nomadfs = @import("nomadfs");
const TestPeer = @import("test_helpers").TestPeer;
const Address = nomadfs.net.compat.Address;

/// Unrouted on typical hosts: the SYN is never answered.
fn silent(last: u8) Address {
    return Address.initIp4(.{ 10, 255, 255, last }, 9);
}

/// Whether this network leaves `silent` addresses unanswered (some refuse
/// them at once, or answer): the timing tests mean nothing otherwise.
fn silenceWorks() bool {
    const started = nomadfs.sync.monotonicMillis();
    const s = nomadfs.net.compat.tcpConnectToAddressTimeout(silent(1), 100) catch
        return nomadfs.sync.monotonicMillis() - started >= 90;
    s.close();
    return false;
}

test "dial race: a live address wins over dead ones listed before it" {
    if (@import("builtin").os.tag != .linux or !silenceWorks()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var b = try TestPeer.init(allocator, 13420);
    defer b.deinit();
    try b.start();
    defer b.stop();

    const started = nomadfs.sync.monotonicMillis();
    const raced = try nomadfs.net.compat.tcpConnectToAny(&.{ silent(1), silent(2), b.listen_addr }, 3000, 250);
    defer raced.stream.close();
    try std.testing.expectEqual(@as(usize, 2), raced.index);
    // Two head starts, not two timeouts.
    try std.testing.expect(nomadfs.sync.monotonicMillis() - started < 1500);

    // All dead: one timeout, not one each.
    const again = nomadfs.sync.monotonicMillis();
    try std.testing.expectError(error.ConnectionTimedOut, nomadfs.net.compat.tcpConnectToAny(&.{ silent(1), silent(2), silent(3) }, 500, 50));
    try std.testing.expect(nomadfs.sync.monotonicMillis() - again < 1200);
}

test "dial race: a refused address starts the next one at once" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var b = try TestPeer.init(allocator, 13421);
    defer b.deinit();
    try b.start();
    defer b.stop();
    const refused = try Address.parseIp("127.0.0.1", 1);
    const started = nomadfs.sync.monotonicMillis();
    const raced = try nomadfs.net.compat.tcpConnectToAny(&.{ refused, refused, b.listen_addr }, 3000, 2000);
    raced.stream.close();
    try std.testing.expect(nomadfs.sync.monotonicMillis() - started < 1000);
    try std.testing.expectError(error.ConnectionRefused, nomadfs.net.compat.tcpConnectToAny(&.{refused}, 3000, 250));
}

test "dial race: another device at an old address is passed over" {
    const allocator = std.testing.allocator;
    var a = try TestPeer.init(allocator, 13422);
    defer a.deinit();
    var other = try TestPeer.init(allocator, 13423);
    defer other.deinit();
    var b = try TestPeer.init(allocator, 13424);
    defer b.deinit();
    for ([_]*TestPeer{ &a, &other, &b }) |p| try p.start();
    defer for ([_]*TestPeer{ &a, &other, &b }) |p| p.stop();

    const conn = try a.manager.connectDirect(&.{ other.listen_addr, b.listen_addr }, a.config.node.swarm_key, b.manager.node_id);
    defer conn.deinit();
    try std.testing.expect(conn.getRemoteNodeID().eql(b.manager.node_id));
    // The other device's connection was not kept.
    try std.testing.expectEqual(@as(usize, 1), a.manager.getConnectionsCount());
    try std.testing.expectError(error.AllAddressesFailed, a.manager.connectDirect(&.{ other.listen_addr, silentPort() }, a.config.node.swarm_key, .{ .bytes = [_]u8{9} ** 32 }));
}

fn silentPort() Address {
    return Address.initIp4(.{ 127, 0, 0, 1 }, 0); // port 0: never dialed
}

test "dial race: an address that connects and says nothing doesn't use up the handshake time" {
    const allocator = std.testing.allocator;
    var a = try TestPeer.init(allocator, 13425);
    defer a.deinit();
    var b = try TestPeer.init(allocator, 13426);
    defer b.deinit();
    for ([_]*TestPeer{ &a, &b }) |p| try p.start();
    defer for ([_]*TestPeer{ &a, &b }) |p| p.stop();
    // The kernel accepts for it; nobody ever reads.
    const mute_addr = try Address.parseIp("127.0.0.1", 13427);
    var mute = try nomadfs.net.compat.listenLoopback(13427);
    defer mute.close();

    const started = nomadfs.sync.monotonicMillis();
    const conn = try a.manager.connectDirect(&.{ mute_addr, b.listen_addr }, a.config.node.swarm_key, b.manager.node_id);
    defer conn.deinit();
    try std.testing.expect(nomadfs.sync.monotonicMillis() - started < 5000); // 10 s before
}

test "dial race: two dials to one device at once leave one connection" {
    const allocator = std.testing.allocator;
    var a = try TestPeer.init(allocator, 13428);
    defer a.deinit();
    var b = try TestPeer.init(allocator, 13429);
    defer b.deinit();
    for ([_]*TestPeer{ &a, &b }) |p| try p.start();
    defer for ([_]*TestPeer{ &a, &b }) |p| p.stop();

    const Dials = struct {
        a: *TestPeer,
        b: *TestPeer,
        failed: std.atomic.Value(u32) = .init(0),
        fn dial(self: *@This(), _: usize) void {
            const conn = self.a.manager.connectToPeer(self.b.listen_addr, self.a.config.node.swarm_key, null) catch {
                _ = self.failed.fetchAdd(1, .monotonic);
                return;
            };
            conn.deinit();
        }
    };
    var dials = Dials{ .a = &a, .b = &b };
    nomadfs.sync.parallelFor(6, 6, &dials, Dials.dial);
    try std.testing.expectEqual(@as(u32, 0), dials.failed.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), a.manager.getConnectionsCount());
}

test "dial race: a frozen device costs one handshake time, however many addresses it has" {
    const allocator = std.testing.allocator;
    var a = try TestPeer.init(allocator, 13430);
    defer a.deinit();
    try a.start();
    defer a.stop();
    var one = try nomadfs.net.compat.listenLoopback(13431);
    defer one.close();
    var two = try nomadfs.net.compat.listenLoopback(13432);
    defer two.close();
    var three = try nomadfs.net.compat.listenLoopback(13433);
    defer three.close();
    const addrs = [_]Address{ Address.initIp4(.{ 127, 0, 0, 1 }, 13431), Address.initIp4(.{ 127, 0, 0, 1 }, 13432), Address.initIp4(.{ 127, 0, 0, 1 }, 13433) };
    const started = nomadfs.sync.monotonicMillis();
    try std.testing.expectError(error.AllAddressesFailed, a.manager.connectDirect(&addrs, a.config.node.swarm_key, .{ .bytes = [_]u8{9} ** 32 }));
    const took = nomadfs.sync.monotonicMillis() - started;
    try std.testing.expect(took >= 4500 and took < 6500);
}

test "dial race: a live address after three mute ones still gets its turn" {
    const allocator = std.testing.allocator;
    var a = try TestPeer.init(allocator, 13434);
    defer a.deinit();
    var b = try TestPeer.init(allocator, 13435);
    defer b.deinit();
    for ([_]*TestPeer{ &a, &b }) |p| try p.start();
    defer for ([_]*TestPeer{ &a, &b }) |p| p.stop();
    var addrs: [4]Address = undefined;
    var mutes: [3]nomadfs.net.compat.Server = undefined;
    for (&mutes, 0..) |*m, i| {
        const port: u16 = @intCast(13436 + i);
        m.* = try nomadfs.net.compat.listenLoopback(port);
        addrs[i] = Address.initIp4(.{ 127, 0, 0, 1 }, port);
    }
    defer for (&mutes) |*m| m.close();
    addrs[3] = b.listen_addr;
    const conn = try a.manager.connectDirect(&addrs, a.config.node.swarm_key, b.manager.node_id);
    conn.deinit();
}
