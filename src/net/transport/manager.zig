const std = @import("std");
const builtin = @import("builtin");
const network = @import("interface.zig");
const config = @import("../../config.zig");
const tcp = @import("tcp.zig");
const noise = @import("noise.zig");
const nat = @import("nat.zig");
const mdns_mod = @import("mdns.zig");
const local_addrs = @import("../local_addrs.zig");
const id = @import("../id.zig");
const sync = @import("../../sync.zig");
const env_mod = @import("../../env.zig");
const device_auth = @import("../../device/auth.zig");

pub const ConnectionManager = struct {
    const ManagedConnection = struct {
        conn: network.Connection,
        last_active: i64,
        handler_thread: ?std.Thread = null,
        /// Opened by this device (openSession).
        dialed: bool = false,
        /// The peer said it rests (rpc.Roles.resting).
        peer_resting: bool = false,
    };

    pub const max_connections = 256;

    allocator: std.mem.Allocator,
    connections: std.ArrayListUnmanaged(ManagedConnection),
    transport_type: config.Config.TransportType,
    identity_key: noise.KeyPair,
    node_id: id.NodeID,
    bound_port: u16 = 0,
    mutex: sync.Mutex = .{},
    stop_mutex: sync.Mutex = .{},
    on_connection_ctx: ?*anyopaque = null,
    on_connection_fn: ?*const fn (ctx: *anyopaque, conn: network.Connection) anyerror!void = null,
    on_discovery_ctx: ?*anyopaque = null,
    on_discovery_fn: ?*const fn (ctx: *anyopaque, peer_id: id.NodeID, addr: network.Address) void = null,
    reaper_thread: ?std.Thread = null,
    upnp_thread: ?std.Thread = null,
    accept_thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    idle_timeout: i64 = 60 * 5,
    handshake_timeout_ms: u32 = tcp.default_handshake_timeout_ms,
    reap_interval_ms: u64 = 10000,
    upnp: nat.UPnP,
    mdns: ?mdns_mod.MDNS = null,
    ref_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    handshake_wg: sync.WaitGroup = .{},
    handshakes: tcp.Handshakes = .{},
    stopping: bool = false,
    tcp_server: ?network.Server = null,
    heap_allocated: bool = false,
    device_auth: ?device_auth.Authenticator = null,
    /// Reaches a device through another one when none of its addresses
    /// answers (discovery/node.zig sets it; transport/relay.zig).
    relay_dialer: ?RelayDialer = null,
    /// Counts connections that closed (not those reaped as idle): a device
    /// that lost one reconnects at once rather than on its next round
    /// (Node's maintenance loop watches it).
    lost: std.atomic.Value(u32) = .init(0),
    /// Wakes the reaper: stopping, or resting changed.
    alarm: sync.Alarm = .{},
    /// Rung when `lost` or `network_changes` moved. Set before start().
    on_news: ?*sync.Alarm = null,
    /// This device rests (Node.setResting).
    resting: std.atomic.Value(bool) = .init(false),
    /// Until when this device counts as just back (monotonic ms): see
    /// `settling`.
    settling_until: std.atomic.Value(i64) = .init(std.math.minInt(i64)),
    /// Counts the times this device joined another network (Node's
    /// maintenance loop reconnects at once).
    network_changes: std.atomic.Value(u32) = .init(0),
    /// The networks it was on when last looked (local_addrs.fingerprint).
    /// Reaper thread only, once it runs.
    networks: u64 = 0,
    traffic: tcp.TrafficCounters = .{},
    /// Devices that just failed every address and the relay: dialing them
    /// again fails at once until `until_ms`, so a device that is gone (an
    /// old identity, a phone off) costs one round of timeouts, not one per
    /// caller. Guarded by `mutex`.
    dial_backoff: [max_dial_backoff]DialBackoff = @splat(.{}),

    pub const max_dial_backoff = 64;
    const backoff_first_ms: i64 = 30 * std.time.ms_per_s;
    /// The same while this device is `settling`, and how long that is.
    const settling_backoff_ms: i64 = 500;
    const settle_ms: i64 = 10 * std.time.ms_per_s;
    // Short: phones change networks, and a relay link drops on LTE.
    const backoff_max_ms: i64 = 2 * std.time.ms_per_min;
    const DialBackoff = struct {
        peer: ?id.NodeID = null,
        until_ms: i64 = 0,
        failures: u8 = 0,
    };

    pub const RelayDialer = struct {
        ctx: *anyopaque,
        /// A connection reference the caller must deinit().
        dialFn: *const fn (ctx: *anyopaque, target: id.NodeID) anyerror!network.Connection,
    };

    pub fn init(allocator: std.mem.Allocator, transport_type: config.Config.TransportType, key_path: ?[]const u8) !ConnectionManager {
        const keypair = try loadOrGenerateKey(allocator, key_path);
        return initExplicit(allocator, transport_type, keypair);
    }

    pub fn create(allocator: std.mem.Allocator, transport_type: config.Config.TransportType, key_path: ?[]const u8) !*ConnectionManager {
        const keypair = try loadOrGenerateKey(allocator, key_path);
        return createExplicit(allocator, transport_type, keypair);
    }

    pub fn createExplicit(allocator: std.mem.Allocator, transport_type: config.Config.TransportType, keypair: noise.KeyPair) !*ConnectionManager {
        const self = try allocator.create(ConnectionManager);
        self.* = initExplicit(allocator, transport_type, keypair);
        self.heap_allocated = true;
        return self;
    }

    pub fn initExplicit(allocator: std.mem.Allocator, transport_type: config.Config.TransportType, keypair: noise.KeyPair) ConnectionManager {
        return .{
            .allocator = allocator,
            .connections = .empty,
            .transport_type = transport_type,
            .identity_key = keypair,
            .node_id = id.NodeID.fromPublicKey(keypair.public_key),
            .bound_port = 0,
            .mutex = .{},
            .stop_mutex = .{},
            .on_connection_ctx = null,
            .on_connection_fn = null,
            .reaper_thread = null,
            .upnp_thread = null,
            .accept_thread = null,
            .running = std.atomic.Value(bool).init(true),
            .upnp = nat.UPnP.init(allocator),
            .mdns = null,
            .ref_count = std.atomic.Value(usize).init(1),
            .stopping = false,
            .tcp_server = null,
            .heap_allocated = false,
        };
    }

    /// Enables device identity verification for every new connection.
    pub fn setDeviceAuthenticator(self: *ConnectionManager, auth: device_auth.Authenticator) void {
        self.device_auth = auth;
    }

    pub fn deviceAuthPtr(self: *ConnectionManager) ?*const device_auth.Authenticator {
        if (self.device_auth) |*auth| return auth;
        return null;
    }

    pub fn ref(self: *ConnectionManager) void {
        _ = self.ref_count.fetchAdd(1, .acquire);
    }

    pub fn deinit(self: *ConnectionManager) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            // Ensure we have visibility of all modifications before destruction
            const allocator = self.allocator;
            const is_heap = self.heap_allocated;
            self.stop();
            if (self.mdns) |*m| {
                m.deinit();
            }
            self.connections.deinit(allocator);
            self.upnp.deinit();
            if (is_heap) {
                allocator.destroy(self);
            }
        }
    }

    pub fn start(self: *ConnectionManager) !void {
        self.stop_mutex.lock();
        defer self.stop_mutex.unlock();

        if (self.reaper_thread != null) return;
        self.mutex.lock();
        self.stopping = false;
        self.mutex.unlock();
        self.handshakes.restart();

        self.running.store(true, .release);
        self.networks = local_addrs.fingerprint();
        self.reaper_thread = try std.Thread.spawn(.{}, ConnectionManager.runReaper, .{self});

        // Start mDNS
        if (self.mdns) |*m| {
            try m.start();
        }
    }

    /// Public wrapper for callers that need the node transport key without
    /// constructing a manager, such as device pairing.
    pub fn loadOrCreateKey(allocator: std.mem.Allocator, explicit_path: ?[]const u8) !noise.KeyPair {
        return loadOrGenerateKey(allocator, explicit_path);
    }

    /// Loads the node key, generating one only where none exists yet. An
    /// existing but unreadable or corrupt key is an error: replacing it
    /// would silently change the node's identity.
    fn loadOrGenerateKey(allocator: std.mem.Allocator, explicit_path: ?[]const u8) !noise.KeyPair {
        if (explicit_path) |path| return loadOrCreateKeyAt(path);

        const key_filename = "node.key";

        // 1. Try CWD
        if (noise.KeyPair.loadFromFile(key_filename)) |kp| {
            return kp;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // 2. Try Home directory
        const home_env = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
        if (env_mod.getEnv(allocator, home_env)) |home| {
            defer allocator.free(home);
            const dot_nomad = try std.fs.path.join(allocator, &.{ home, ".nomadfs" });
            defer allocator.free(dot_nomad);

            // Ensure directory exists
            const io = std.Io.Threaded.global_single_threaded.io();
            std.Io.Dir.cwd().createDirPath(io, dot_nomad) catch {};

            const key_path = try std.fs.path.join(allocator, &.{ dot_nomad, key_filename });
            defer allocator.free(key_path);
            return loadOrCreateKeyAt(key_path);
        }

        // 3. Fallback: Generate and save in CWD
        return loadOrCreateKeyAt(key_filename);
    }

    fn loadOrCreateKeyAt(path: []const u8) !noise.KeyPair {
        if (noise.KeyPair.loadFromFile(path)) |kp| {
            return kp;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                std.debug.print("Refusing to replace unusable key file '{s}': {any}\n", .{ path, err });
                return err;
            },
        }
        const kp = noise.KeyPair.generate();
        try kp.saveToFile(path);
        return kp;
    }

    pub fn stop(self: *ConnectionManager) void {
        self.stop_mutex.lock();
        defer self.stop_mutex.unlock();

        self.mutex.lock();
        if (self.stopping) {
            self.mutex.unlock();
            return;
        }
        self.stopping = true;

        self.running.store(false, .release);
        self.mutex.unlock();
        self.alarm.ring();
        self.handshakes.stop();
        if (self.mdns) |*m| {
            m.stop();
        }
        // The accept thread ends before the listener closes: closing a
        // socket under a blocked accept is fatal on Windows.
        if (self.tcp_server) |*s| s.interrupt();
        if (self.accept_thread) |t| {
            t.join();
            self.accept_thread = null;
        }
        if (self.tcp_server) |*s| {
            s.close();
            self.tcp_server = null;
        }

        // Wait for all handshake threads to finish without holding the lock
        // as they might need to acquire it to add themselves or clean up.
        self.handshake_wg.wait();
        self.handshakes.wg.wait();

        // Collect and cleanup connections and their handler threads
        self.mutex.lock();
        while (self.connections.items.len > 0) {
            const mc = self.connections.pop().?;
            self.mutex.unlock();

            retireConnection(mc);

            self.mutex.lock();
        }
        self.mutex.unlock();

        if (self.reaper_thread) |t| {
            t.join();
            self.reaper_thread = null;
        }

        if (self.upnp_thread) |t| {
            t.join();
            self.upnp_thread = null;
        }

        // Mappings use an infinite lease; remove ours so the router does not
        // keep forwarding the port after we exit. Bounded by UPnP timeouts.
        if (self.upnp.mapped_port) |port| {
            self.upnp.deletePortMap(port, "TCP") catch |err| {
                std.debug.print("UPnP: Failed to delete port mapping {d}: {any}\n", .{ port, err });
            };
        }
    }

    /// When this device left or joined a network: what was tied to the old
    /// one is ended now. It would look alive for most of a minute, and keep
    /// whoever waits on it from going on.
    /// `now`: local_addrs.fingerprint().
    fn lookAtNetworks(self: *ConnectionManager, now: u64) void {
        if (now == self.networks) return;
        self.networks = now;
        self.maintainConnections();
        self.handshakes.abortStranded();
        if (now == 0) return; // on none: nobody to dial yet
        std.debug.print("network: changed; reconnecting\n", .{});
        self.settle();
        _ = self.network_changes.fetchAdd(1, .acq_rel);
        if (self.on_news) |news| news.ring();
    }

    /// This device rests, or no longer does: its connections with it.
    pub fn setResting(self: *ConnectionManager, on: bool) void {
        if (self.resting.swap(on, .acq_rel) and !on) self.settle();
        self.mutex.lock();
        for (self.connections.items) |mc| mc.conn.setResting(on or mc.peer_resting);
        self.mutex.unlock();
        self.alarm.ring();
    }

    /// This device just started, woke up or joined another network: for a
    /// few seconds, a device that doesn't answer may be one it has yet to
    /// find its way back to (through the relay, say).
    pub fn settle(self: *ConnectionManager) void {
        self.settling_until.store(sync.monotonicMillis() + settle_ms, .release);
    }
    /// Whether that is so now, and there is any use in waiting.
    pub fn settling(self: *const ConnectionManager) bool {
        return self.running.load(.acquire) and sync.monotonicMillis() < self.settling_until.load(.acquire);
    }

    /// `peer` rests, or no longer does.
    pub fn setPeerResting(self: *ConnectionManager, peer: id.NodeID, on: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.connections.items) |*mc| {
            if (!mc.conn.getRemoteNodeID().eql(peer)) continue;
            mc.peer_resting = on;
            mc.conn.setResting(on or self.resting.load(.acquire));
        }
    }

    /// Upkeep of every connection: closes the ones found dead.
    fn maintainConnections(self: *ConnectionManager) void {
        // Maintenance may send resets. Keep references, but never keep
        // the pool locked across transport writes or shutdown cannot run.
        var active: [max_connections]network.Connection = undefined;
        self.mutex.lock();
        var active_count: usize = 0;
        for (self.connections.items) |mc| {
            const vtable = mc.conn.vtable orelse continue;
            if (vtable.maintain == null) continue;
            mc.conn.retain();
            active[active_count] = mc.conn;
            active_count += 1;
        }
        self.mutex.unlock();
        for (active[0..active_count]) |conn| {
            conn.maintain();
            conn.deinit();
        }
    }

    fn runReaper(self: *ConnectionManager) void {
        var reaped = sync.monotonicMillis();
        while (true) {
            const resting = self.resting.load(.acquire);
            const next_reap = reaped + @as(i64, @intCast(self.reap_interval_ms * @as(u64, if (resting) 3 else 1)));
            const look_ms: i64 = if (resting) 10_000 else 1000;
            const left = @max(0, next_reap - sync.monotonicMillis());
            self.alarm.wait(@as(u64, @intCast(@min(left, look_ms))) * std.time.ns_per_ms);
            if (!self.running.load(.acquire)) break;
            self.lookAtNetworks(local_addrs.fingerprint());
            if (sync.monotonicMillis() < next_reap) continue;
            reaped = sync.monotonicMillis();

            self.maintainConnections();

            self.mutex.lock();
            var i: usize = 0;
            const now = sync.timestamp();
            while (i < self.connections.items.len) {
                const mc = &self.connections.items[i];
                // A connection someone is using is active by definition.
                if (mc.conn.isInUse()) mc.last_active = now;
                const is_idle = (now - mc.last_active) > self.idle_timeout;
                const is_closed = mc.conn.isClosed();

                if (is_closed or is_idle) {
                    if (is_closed) {
                        _ = self.lost.fetchAdd(1, .monotonic);
                        if (self.on_news) |news| news.ring();
                    }
                    const removed_mc = self.connections.orderedRemove(i);
                    self.mutex.unlock();
                    retireConnection(removed_mc);
                    self.mutex.lock();
                } else {
                    i += 1;
                }
            }
            self.mutex.unlock();
        }
    }

    /// Tears down a connection already removed from `connections`: signal
    /// shutdown, wait for its handler, then drop the manager's reference.
    /// Other holders keep the connection alive until they release it.
    fn retireConnection(mc: ManagedConnection) void {
        mc.conn.close();
        if (mc.handler_thread) |t| t.join();
        mc.conn.deinit();
    }

    /// Drops pooled sessions authenticated as this device or transport node.
    pub fn trafficTotals(self: *const ConnectionManager) struct { sent: u64, received: u64 } {
        return .{
            .sent = self.traffic.sent.load(.monotonic),
            .received = self.traffic.received.load(.monotonic),
        };
    }

    /// Closes every connection authenticated as `device` (its device
    /// identity, not a transport ID); returns how many.
    pub fn closeDevice(self: *ConnectionManager, device: id.DeviceID) usize {
        var removed: [max_connections]ManagedConnection = undefined;
        var count: usize = 0;
        self.mutex.lock();
        var i: usize = 0;
        while (i < self.connections.items.len) {
            const remote = self.connections.items[i].conn.getRemoteDeviceID();
            if (remote != null and std.mem.eql(u8, &remote.?.bytes, &device.bytes)) {
                removed[count] = self.connections.orderedRemove(i);
                count += 1;
            } else i += 1;
        }
        self.mutex.unlock();
        // All signalled before any is waited for, as closePeer does.
        for (removed[0..count]) |mc| mc.conn.close();
        for (removed[0..count]) |mc| retireConnection(mc);
        return count;
    }

    pub fn closePeer(self: *ConnectionManager, peer: id.NodeID) usize {
        var removed: [max_connections]ManagedConnection = undefined;
        var count: usize = 0;
        self.mutex.lock();
        var i: usize = 0;
        while (i < self.connections.items.len) {
            const conn = self.connections.items[i].conn;
            const device = conn.getRemoteDeviceID();
            if (conn.getRemoteNodeID().eql(peer) or (device != null and device.?.eql(peer))) {
                removed[count] = self.connections.orderedRemove(i);
                count += 1;
            } else i += 1;
        }
        self.mutex.unlock();
        for (removed[0..count]) |mc| mc.conn.close();
        for (removed[0..count]) |mc| retireConnection(mc);
        return count;
    }

    pub fn getConnectionsCount(self: *ConnectionManager) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.connections.items.len;
    }

    /// Returns a new reference; the caller must deinit() it.
    pub fn getConnection(self: *ConnectionManager, index: usize) ?network.Connection {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (index >= self.connections.items.len) return null;
        const conn = self.connections.items[index].conn;
        conn.retain();
        return conn;
    }

    /// Finds a live connection and returns a new reference to it. With a
    /// node ID only the authenticated ID counts (another node may now sit at
    /// a known address); without one, any of `addresses` matches.
    /// Caller holds self.mutex.
    /// A live connection to the peer, a direct one if there is one: a
    /// relayed connection (its peer address unspecified) can't be relayed
    /// through again, so a device reached only that way is unreachable
    /// from outside. `direct_only` skips relayed ones altogether.
    fn findConnectionLocked(self: *ConnectionManager, addresses: []const network.Address, remote_node_id: ?id.NodeID) ?network.Connection {
        return self.findConnectionKindLocked(addresses, remote_node_id, false);
    }

    fn findConnectionKindLocked(self: *ConnectionManager, addresses: []const network.Address, remote_node_id: ?id.NodeID, direct_only: bool) ?network.Connection {
        var relayed: ?*ManagedConnection = null;
        for (self.connections.items) |*mc| {
            if (mc.conn.isClosed()) continue;
            const matches = if (remote_node_id) |target_id|
                mc.conn.getRemoteNodeID().eql(target_id)
            else for (addresses) |addr| {
                if (addressesMatch(mc.conn.getPeerAddress(), addr)) break true;
            } else false;
            if (!matches) continue;
            if (mc.conn.getPeerAddress().isUnspecified()) {
                if (relayed == null) relayed = mc;
                continue;
            }
            return useLocked(mc);
        }
        if (direct_only) return null;
        return if (relayed) |mc| useLocked(mc) else null;
    }

    fn useLocked(mc: *ManagedConnection) network.Connection {
        mc.last_active = sync.timestamp();
        mc.conn.retain();
        return mc.conn;
    }

    /// Whether a live connection to `peer` exists (direct or relayed).
    /// Unlike existingConnection it doesn't count as using it, so asking
    /// never keeps an idle connection from being closed.
    pub fn isConnected(self: *ConnectionManager, peer: id.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.connections.items) |mc| {
            if (!mc.conn.isClosed() and mc.conn.getRemoteNodeID().eql(peer)) return true;
        }
        return false;
    }

    /// Copies the IDs of the devices with a live connection (direct or
    /// relayed, each once) into `out`; returns how many. Allocates nothing
    /// and doesn't count as using them.
    pub fn copyConnectedIDs(self: *ConnectionManager, out: []id.NodeID) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.connections.items) |mc| {
            if (n >= out.len) break;
            if (mc.conn.isClosed()) continue;
            const peer = mc.conn.getRemoteNodeID();
            for (out[0..n]) |known| {
                if (known.eql(peer)) break;
            } else {
                out[n] = peer;
                n += 1;
            }
        }
        return n;
    }

    /// Whether the only connection to `peer` runs through a relay.
    pub fn onlyRelayed(self: *ConnectionManager, peer: id.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        var any = false;
        for (self.connections.items) |mc| {
            if (mc.conn.isClosed() or !mc.conn.getRemoteNodeID().eql(peer)) continue;
            if (!mc.conn.getPeerAddress().isUnspecified()) return false;
            any = true;
        }
        return any;
    }

    fn threadWrapper(cb: *const fn (*anyopaque, network.Connection) anyerror!void, ctx: *anyopaque, conn: network.Connection) void {
        cb(ctx, conn) catch |err| {
            if (err != error.SessionClosed and err != error.EndOfStream and err != error.ConnectionResetByPeer) {
                std.debug.print("Connection handler error: {any}\n", .{err});
            }
        };
    }

    /// Registers `conn` and starts its handler. On success the manager takes
    /// over the caller's reference; on error the caller still owns it and
    /// nothing was registered.
    /// What the TCP accept loop needs from this manager.
    fn tcpOwner(self: *ConnectionManager) tcp.Owner {
        return .{
            .ctx = self,
            .handshakes = &self.handshakes,
            .handshake_wg = &self.handshake_wg,
            .traffic = &self.traffic,
            .addConnection = addConnectionOpaque,
        };
    }

    fn addConnectionOpaque(ctx: *anyopaque, conn: network.Connection) anyerror!void {
        const self: *ConnectionManager = @ptrCast(@alignCast(ctx));
        return self.addConnection(conn);
    }

    pub fn addConnection(self: *ConnectionManager, conn: network.Connection) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.addConnectionLocked(conn, false);
    }

    fn addConnectionLocked(self: *ConnectionManager, conn: network.Connection, dialed: bool) !void {
        if (self.stopping) return error.ManagerStopping;
        if (self.connections.items.len >= max_connections) {
            conn.close();
            return error.TooManyConnections;
        }

        // Reserve first so that nothing can fail after the handler starts.
        try self.connections.ensureUnusedCapacity(self.allocator, 1);

        var handler_thread: ?std.Thread = null;
        if (self.on_connection_fn) |cb| {
            handler_thread = try std.Thread.spawn(.{}, threadWrapper, .{ cb, self.on_connection_ctx.?, conn });
        }

        self.connections.appendAssumeCapacity(.{
            .conn = conn,
            .last_active = sync.timestamp(),
            .handler_thread = handler_thread,
            .dialed = dialed,
        });
        conn.setResting(self.resting.load(.acquire));
        self.clearBackoffLocked(conn.getRemoteNodeID());
    }

    pub fn setConnectionHandler(self: *ConnectionManager, ctx: anytype, comptime handler: fn (@TypeOf(ctx), network.Connection) anyerror!void) void {
        const ContextType = @TypeOf(ctx);
        const Wrapper = struct {
            fn wrap(c: *anyopaque, conn: network.Connection) anyerror!void {
                const typed_ctx: ContextType = @ptrCast(@alignCast(c));
                return handler(typed_ctx, conn);
            }
        };
        self.on_connection_ctx = ctx;
        self.on_connection_fn = Wrapper.wrap;
    }

    pub fn setDiscoveryHandler(self: *ConnectionManager, ctx: anytype, comptime handler: fn (@TypeOf(ctx), id.NodeID, network.Address) void) void {
        const ContextType = @TypeOf(ctx);
        const Wrapper = struct {
            fn wrap(c: *anyopaque, peer_id: id.NodeID, addr: network.Address) void {
                const typed_ctx: ContextType = @ptrCast(@alignCast(c));
                handler(typed_ctx, peer_id, addr);
            }
        };
        self.on_discovery_ctx = ctx;
        self.on_discovery_fn = Wrapper.wrap;
    }

    fn onMdnsDiscovery(ctx: ?*anyopaque, peer_id: id.NodeID, addr: network.Address) void {
        if (ctx) |c| {
            const self: *ConnectionManager = @ptrCast(@alignCast(c));
            if (self.on_discovery_fn) |cb| {
                cb(self.on_discovery_ctx.?, peer_id, addr);
            }
        }
    }

    pub fn listen(self: *ConnectionManager, cfg: config.Config, running: ?*std.atomic.Value(bool)) !void {
        self.stop_mutex.lock();
        defer self.stop_mutex.unlock();
        _ = running;
        if (self.tcp_server != null) return;
        self.mutex.lock();
        self.stopping = false;
        self.mutex.unlock();
        self.running.store(true, .release);
        self.handshakes.restart();
        if (self.mdns) |*m| m.deinit();
        self.mdns = null;
        // Unwind every partially started service before a retry.
        errdefer {
            if (self.mdns) |*m| m.deinit();
            self.mdns = null;
            if (self.tcp_server) |*server| server.deinit();
            self.tcp_server = null;
            if (self.upnp_thread) |t| t.join();
            self.upnp_thread = null;
        }
        self.bound_port = cfg.network.port;

        // Initialize mDNS

        if (cfg.network.enable_mdns) {
            self.mdns = mdns_mod.MDNS.init(
                self.allocator,
                self.node_id,
                cfg.network.port,
                mdns_mod.MDNS_PORT,
                onMdnsDiscovery,
                self,
            );

            try self.mdns.?.start();
        }

        // Attempt UPnP in background
        if (cfg.network.upnp_enabled) {
            self.upnp_thread = try std.Thread.spawn(.{}, struct {
                fn run(cm: *ConnectionManager, p: u16) void {
                    cm.upnp.discoverGateway() catch |err| {
                        std.debug.print("UPnP Discovery failed: {any}\n", .{err});
                        return;
                    };

                    const local_ip = cm.upnp.getLocalIP() catch |err| {
                        std.debug.print("UPnP failed to determine local IP: {any}\n", .{err});
                        return;
                    };
                    defer cm.allocator.free(local_ip);

                    cm.upnp.mapPort(p, "TCP", local_ip) catch |err| {
                        std.debug.print("UPnP Port Mapping failed: {any}\n", .{err});
                        return;
                    };
                }
            }.run, .{ self, cfg.network.port });
        }

        switch (self.transport_type) {
            .tcp => {
                self.tcp_server = try tcp.listen(self.allocator, .{
                    .port = cfg.network.port,
                    .handshake_timeout_ms = self.handshake_timeout_ms,
                    .swarm_key = cfg.node.swarm_key,
                    .static_key = self.identity_key,
                    .running = &self.running,
                    .owner = self.tcpOwner(),
                    .device_auth = self.deviceAuthPtr(),
                });

                self.accept_thread = try std.Thread.spawn(.{}, tcp.runAcceptLoop, .{
                    self.allocator,
                    self.tcp_server.?,
                    tcp.ListenConfig{
                        .port = cfg.network.port,
                        .handshake_timeout_ms = self.handshake_timeout_ms,
                        .swarm_key = cfg.node.swarm_key,
                        .static_key = self.identity_key,
                        .running = &self.running,
                        .owner = self.tcpOwner(),
                        .device_auth = self.deviceAuthPtr(),
                    },
                });
            },
            .quic => {
                return error.QuicNotImplemented;
            },
        }
    }

    /// Returns a connection reference the caller must deinit(). When no
    /// address answers and the device is known by ID, tries to reach it
    /// through another device (relay_dialer).
    pub fn connectToPeerMulti(self: *ConnectionManager, addresses: []const network.Address, swarm_key: []const u8, remote_node_id: ?id.NodeID) !network.Connection {
        if (remote_node_id) |target| {
            if (self.existingConnection(target)) |conn| return conn;
            if (self.dialBackedOff(target)) return error.PeerUnreachable;
        }
        const changes = self.network_changes.load(.acquire);
        const conn = self.dialAny(addresses, swarm_key, remote_node_id) catch |err| {
            if (remote_node_id) |target| self.noteDialFailed(target, changes);
            return err;
        };
        return conn;
    }

    fn dialAny(self: *ConnectionManager, addresses: []const network.Address, swarm_key: []const u8, remote_node_id: ?id.NodeID) !network.Connection {
        const direct_err = if (self.connectDirect(addresses, swarm_key, remote_node_id)) |conn| return conn else |err| err;
        const target = remote_node_id orelse return direct_err;
        return self.dialRelay(target) catch direct_err;
    }

    fn dialRelay(self: *ConnectionManager, target: id.NodeID) !network.Connection {
        const dialer = self.relay_dialer orelse return error.NoRelay;
        if (target.eql(self.node_id)) return error.NoRelay;
        return dialer.dialFn(dialer.ctx, target) catch |err| {
            std.debug.print("ConnectionManager: no relay reaches {x}: {any}\n", .{ target.bytes[0..4], err });
            return err;
        };
    }

    /// The rest of connectToPeerMulti for a caller whose connectDirect to
    /// `target` just failed: the connection there is by now, or one through
    /// another device. Failing starts `target`'s dial backoff.
    pub fn connectRelayed(self: *ConnectionManager, target: id.NodeID) !network.Connection {
        if (self.existingConnection(target)) |conn| return conn;
        const changes = self.network_changes.load(.acquire);
        return self.dialRelay(target) catch |err| {
            self.noteDialFailed(target, changes);
            return err;
        };
    }

    /// Whether `peer` failed every address recently (and its relay), so a
    /// dial would fail at once with error.PeerUnreachable. Caller doesn't
    /// hold `mutex`.
    pub fn dialBackedOff(self: *ConnectionManager, peer: id.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = sync.monotonicMillis();
        for (&self.dial_backoff) |*b| if (b.peer) |p| if (p.eql(peer)) return now < b.until_ms;
        return false;
    }

    /// `changes`: network_changes when the dial began. A dial that this
    /// device changing networks cut short says nothing about `peer`.
    fn noteDialFailed(self: *ConnectionManager, peer: id.NodeID, changes: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.network_changes.load(.acquire) != changes) return;
        const now = sync.monotonicMillis();
        const settling_now = self.settling();
        // Its slot, else a free one, else the one that ends soonest.
        var slot = &self.dial_backoff[0];
        for (&self.dial_backoff) |*b| {
            if (b.peer) |p| if (p.eql(peer)) {
                slot = b;
                break;
            };
            if (b.peer == null and slot.peer != null) slot = b;
            if (b.peer != null and slot.peer != null and b.until_ms < slot.until_ms) slot = b;
        }
        const failures: u8 = if (slot.peer != null and slot.peer.?.eql(peer)) slot.failures +| 1 else 1;
        const shift: u6 = @intCast(@min(failures - 1, 5));
        // Too early to tell: whoever reconnects must not find it given up on.
        if (settling_now) {
            slot.* = .{ .peer = peer, .failures = 0, .until_ms = now + settling_backoff_ms };
            return;
        }
        slot.* = .{ .peer = peer, .failures = failures, .until_ms = now + @min(backoff_first_ms << shift, backoff_max_ms) };
    }

    /// Forgets every dial backoff (this device was cut off: the failures
    /// were its own, not the peers').
    pub fn clearAllBackoff(self: *ConnectionManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.dial_backoff = @splat(.{});
    }

    /// Forgets `peer`'s dial backoff: the next dial tries it at once.
    pub fn clearBackoff(self: *ConnectionManager, peer: id.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearBackoffLocked(peer);
    }

    /// A connection to `peer` exists (dialed or accepted): it's reachable.
    /// Caller holds `mutex`.
    fn clearBackoffLocked(self: *ConnectionManager, peer: id.NodeID) void {
        for (&self.dial_backoff) |*b| if (b.peer) |p| if (p.eql(peer)) {
            b.* = .{};
        };
    }

    /// The live connection to `node_id`, or null; a reference the caller
    /// must deinit().
    pub fn existingConnection(self: *ConnectionManager, node_id: id.NodeID) ?network.Connection {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.findConnectionLocked(&.{}, node_id);
    }

    /// References to every live connection; deinit each, then free the
    /// slice.
    pub fn liveConnections(self: *ConnectionManager, allocator: std.mem.Allocator) ![]network.Connection {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out: std.ArrayList(network.Connection) = .empty;
        errdefer {
            for (out.items) |c| c.deinit();
            out.deinit(allocator);
        }
        for (self.connections.items) |mc| {
            if (mc.conn.isClosed()) continue;
            try out.ensureUnusedCapacity(allocator, 1);
            mc.conn.retain();
            out.appendAssumeCapacity(mc.conn);
        }
        return out.toOwnedSlice(allocator);
    }

    /// A handshake's time while the device has other addresses to try.
    const impatient_handshake_ms: i64 = 2000;
    /// Enough for a slow link: a handshake is two round trips.
    const min_handshake_ms: i64 = 1000;
    /// The time for handshakes on connections this device opens, for all of
    /// a device's addresses together. They connected within
    /// tcp.connect_timeout_ms, so the link is not that slow: a frozen device
    /// is, and a dial round lasts as long as its slowest dial.
    const dial_handshake_ms: u32 = 5000;

    /// connectToPeerMulti without the relay: only the addresses given (a
    /// relay dialing on another device's behalf, so relays never chain).
    pub fn connectDirect(self: *ConnectionManager, addresses: []const network.Address, swarm_key: []const u8, remote_node_id: ?id.NodeID) !network.Connection {
        if (self.transport_type != .tcp) return error.QuicNotImplemented;
        if (try self.reusable(addresses, remote_node_id)) |c| return c;

        // Best kind of address first, in a copy.
        const sorted_addrs = try self.allocator.dupe(network.Address, addresses);
        defer self.allocator.free(sorted_addrs);

        local_addrs.sortForDialing(sorted_addrs);

        // Port 0, multicast, link-local and the like can't be a peer; they
        // sort last.
        var left = sorted_addrs;
        while (left.len > 0 and local_addrs.classify(left[left.len - 1]) == .invalid) left.len -= 1;

        // The first to answer wins; one that then turns out to be another
        // device is dropped and the rest race again. One that connects and
        // says nothing (a frozen device, some other program) gets only part
        // of the handshake time there is for them all.
        var budget_ms: i64 = @min(self.handshake_timeout_ms, dial_handshake_ms);
        while (left.len > 0 and budget_ms > 0) {
            if (try self.reusable(addresses, remote_node_id)) |c| return c;
            const racing = left[0..@min(left.len, network.compat.max_connect_race)];
            const raced = tcp.race(racing) catch |err| {
                for (racing) |addr| std.debug.print("ConnectionManager: Failed to dial {f}: {any}\n", .{ addr, err });
                left = left[racing.len..];
                continue;
            };
            const addr = racing[raced.index];
            // A share for each address left, so that a later one gets a try;
            // most of many are dead and need none, so not too small a one.
            const share_ms = @divTrunc(budget_ms, @as(i64, @intCast(left.len)));
            const timeout_ms = @min(budget_ms, if (left.len > 1) std.math.clamp(share_ms, min_handshake_ms, impatient_handshake_ms) else budget_ms);
            const started = sync.monotonicMillis();
            const err = if (self.openSession(raced.stream, addr, swarm_key, remote_node_id, @intCast(timeout_ms))) |conn| return conn else |err| err;
            budget_ms -= sync.monotonicMillis() - started;
            std.debug.print("ConnectionManager: Failed to dial {f}: {any}\n", .{ addr, err });
            std.mem.copyForwards(network.Address, left[raced.index .. left.len - 1], left[raced.index + 1 ..]);
            left.len -= 1;
        }

        return error.AllAddressesFailed;
    }

    /// Returns a connection reference the caller must deinit().
    pub fn connectToPeer(self: *ConnectionManager, address: network.Address, swarm_key: []const u8, remote_node_id: ?id.NodeID) !network.Connection {
        if (self.transport_type != .tcp) return error.QuicNotImplemented;
        if (try self.reusable(&.{address}, remote_node_id)) |c| return c;
        const raced = try tcp.race(&.{address});
        return self.openSession(raced.stream, address, swarm_key, remote_node_id, @min(self.handshake_timeout_ms, dial_handshake_ms));
    }

    /// A direct connection there already is, as a new reference, or null;
    /// an error when nothing may be dialed any more.
    fn reusable(self: *ConnectionManager, addresses: []const network.Address, remote_node_id: ?id.NodeID) !?network.Connection {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.ManagerStopping;
        return self.findConnectionKindLocked(addresses, remote_node_id, true);
    }

    /// Handshakes over `stream` (whose ownership it takes) and registers the
    /// connection. Returns a reference the caller must deinit().
    fn openSession(self: *ConnectionManager, stream: network.TcpStream, address: network.Address, swarm_key: []const u8, remote_node_id: ?id.NodeID, timeout_ms: u32) !network.Connection {
        const conn = try tcp.handshake(self.allocator, stream, address, swarm_key, self.identity_key, timeout_ms, self.deviceAuthPtr(), &self.handshakes, &self.traffic);
        errdefer conn.deinit();

        // The Noise handshake authenticated the remote key; make sure
        // it belongs to the node we meant to reach.
        if (remote_node_id) |expected| {
            if (!conn.getRemoteNodeID().eql(expected)) return error.PeerIdMismatch;
        }

        // Released after the lock: the last reference joins its reader.
        const kept = try self.registerDialed(conn) orelse return conn;
        conn.deinit();
        return kept;
    }

    /// Registers `conn`, which this device just opened, or returns the one
    /// (a new reference) that another dial opened to the same device in the
    /// meantime: a bootstrap peer that is also a known device. Only against
    /// our own dials: when two devices dial each other, both would drop the
    /// other's. The caller keeps its reference to `conn` in every case.
    fn registerDialed(self: *ConnectionManager, conn: network.Connection) !?network.Connection {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.ManagerStopping;
        for (self.connections.items) |*mc| {
            if (!mc.dialed or mc.conn.isClosed() or !mc.conn.getRemoteNodeID().eql(conn.getRemoteNodeID())) continue;
            return useLocked(mc);
        }
        try self.addConnectionLocked(conn, true);
        conn.retain(); // the caller's; the manager has the one it came with
        return null;
    }
};

fn addressesMatch(a: network.Address, b: network.Address) bool {
    return a.eql(b);
}

const TestConnection = struct {
    node: id.NodeID,
    device: ?id.NodeID = null,
    closed: bool = false,
    released: usize = 0,
    fn stream(_: *anyopaque) anyerror!network.Stream {
        return error.SessionClosed;
    }
    fn address(_: *anyopaque) network.Address {
        return network.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
    }
    fn nodeId(ctx: *anyopaque) id.NodeID {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.node;
    }
    fn deviceId(ctx: *anyopaque) ?id.NodeID {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.device;
    }
    fn close(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.closed = true;
    }
    fn retain(_: *anyopaque) void {}
    fn deinit(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.released += 1;
    }
    fn isClosed(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.closed;
    }
    fn isInUse(_: *anyopaque) bool {
        return false;
    }
    fn connection(self: *@This()) network.Connection {
        return network.Connection.init(self, &vtable);
    }
    const vtable: network.Connection.ConnectionVTable = .{
        .openStream = stream,
        .acceptStream = stream,
        .getPeerAddress = address,
        .getRemoteNodeID = nodeId,
        .getRemoteDeviceID = deviceId,
        .close = close,
        .retain = retain,
        .deinit = deinit,
        .isClosed = isClosed,
        .isInUse = isInUse,
    };
};

test "closeDevice closes only the connections authenticated as that device" {
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    const device_bytes = [_]u8{5} ** 32;
    var authed = TestConnection{ .node = .{ .bytes = .{6} ** 32 }, .device = .{ .bytes = device_bytes } };
    // A transport node whose ID happens to equal the device bytes: not it.
    var lookalike = TestConnection{ .node = .{ .bytes = device_bytes } };
    var other = TestConnection{ .node = .{ .bytes = .{7} ** 32 }, .device = .{ .bytes = .{8} ** 32 } };
    try manager.addConnection(authed.connection());
    try manager.addConnection(lookalike.connection());
    try manager.addConnection(other.connection());
    try std.testing.expectEqual(@as(usize, 1), manager.closeDevice(.{ .bytes = device_bytes }));
    try std.testing.expect(authed.closed and !lookalike.closed and !other.closed);
    try std.testing.expectEqual(@as(usize, 2), manager.getConnectionsCount());
    manager.stop();
}

test "pool caps sessions and closes every matching device or node" {
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    const peer = id.NodeID{ .bytes = .{1} ** 32 };
    const other = id.NodeID{ .bytes = .{2} ** 32 };
    var mocks: [ConnectionManager.max_connections + 1]TestConnection = undefined;
    for (&mocks) |*mock| mock.* = .{ .node = other };
    mocks[0].node = peer;
    mocks[1].device = peer;
    for (mocks[0..ConnectionManager.max_connections]) |*mock| try manager.addConnection(mock.connection());
    try std.testing.expectError(error.TooManyConnections, manager.addConnection(mocks[ConnectionManager.max_connections].connection()));
    try std.testing.expect(mocks[ConnectionManager.max_connections].closed);
    try std.testing.expectEqual(@as(usize, 2), manager.closePeer(peer));
    try std.testing.expectEqual(@as(usize, 0), manager.closePeer(peer));
    try std.testing.expect(mocks[0].closed and mocks[1].closed);
    try std.testing.expectEqual(@as(usize, 1), mocks[0].released);
    try std.testing.expectEqual(@as(usize, ConnectionManager.max_connections - 2), manager.getConnectionsCount());
    manager.stop();
    for (mocks[0..ConnectionManager.max_connections]) |mock| try std.testing.expectEqual(@as(usize, 1), mock.released);
}

test "stop joins mDNS callbacks without the pool mutex" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    manager.mdns = mdns_mod.MDNS.init(std.testing.allocator, manager.node_id, 0, 0, ConnectionManager.onMdnsDiscovery, &manager);
    manager.mdns.?.running.store(true, .release);
    manager.mdns.?.thread = try std.Thread.spawn(.{}, struct {
        fn run(cm: *ConnectionManager) void {
            while (cm.mdns.?.running.load(.acquire)) sync.sleep(std.time.ns_per_ms);
            cm.mutex.lock();
            defer cm.mutex.unlock();
        }
    }.run, .{&manager});
    manager.stop();
    try std.testing.expect(manager.mdns.?.thread == null);
}

test "listen is idempotent and can restart after stop" {
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    const cfg = config.Config{
        .node = .{ .nickname = "test", .swarm_key = "x" ** 32 },
        .storage = .{ .enabled = false, .storage_path = "" },
        .network = .{ .port = 0, .bootstrap_peers = &.{}, .transport = .tcp, .upnp_enabled = false, .enable_mdns = false },
    };
    try manager.start();
    try manager.listen(cfg, null);
    const handle = manager.tcp_server.?.inner.socket.handle;
    try manager.listen(cfg, null);
    try std.testing.expectEqual(handle, manager.tcp_server.?.inner.socket.handle);
    manager.stop();
    try std.testing.expect(manager.accept_thread == null and manager.tcp_server == null);
    try manager.start();
    try manager.listen(cfg, null);
    try std.testing.expect(manager.accept_thread != null and manager.tcp_server != null);
    manager.stop();
}

test "manager: a device that failed every address is not dialed again until its backoff ends" {
    const manager = try ConnectionManager.createExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    const peer = id.NodeID{ .bytes = [_]u8{0x42} ** 32 };
    try std.testing.expect(!manager.dialBackedOff(peer));
    manager.noteDialFailed(peer, 0);
    try std.testing.expect(manager.dialBackedOff(peer));
    // Fails at once, without dialing (no address would answer anyway).
    try std.testing.expectError(error.PeerUnreachable, manager.connectToPeerMulti(&.{}, "", peer));
    manager.mutex.lock();
    manager.clearBackoffLocked(peer);
    manager.mutex.unlock();
    try std.testing.expect(!manager.dialBackedOff(peer));
}

test "joining another network is counted once, leaving one is not" {
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    manager.networks = 5;
    manager.lookAtNetworks(5);
    try std.testing.expectEqual(@as(u32, 0), manager.network_changes.load(.acquire));
    manager.lookAtNetworks(0); // on none: nobody to dial
    try std.testing.expectEqual(@as(u32, 0), manager.network_changes.load(.acquire));
    manager.lookAtNetworks(5); // back on the same one: its connections are gone
    manager.lookAtNetworks(5);
    try std.testing.expectEqual(@as(u32, 1), manager.network_changes.load(.acquire));
}

test "a dial cut short by a network change is not held against the device" {
    var manager = ConnectionManager.initExplicit(std.testing.allocator, .tcp, noise.KeyPair.generate());
    defer manager.deinit();
    const peer = id.NodeID{ .bytes = .{1} ** 32 };
    _ = manager.network_changes.fetchAdd(1, .acq_rel);
    manager.noteDialFailed(peer, 0);
    try std.testing.expect(!manager.dialBackedOff(peer));
    manager.noteDialFailed(peer, 1);
    try std.testing.expect(manager.dialBackedOff(peer));
}
