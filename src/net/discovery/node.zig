const sync = @import("../../sync.zig");
const std = @import("std");
const id = @import("../id.zig");
const kbucket = @import("kbucket.zig");
const rpc = @import("rpc.zig");
const network = @import("../transport/mod.zig");
const relay = network.relay;
const local_addrs = @import("../local_addrs.zig");
const lookup_mod = @import("lookup.zig");
const StorageEngine = @import("../../storage/engine.zig").StorageEngine;
const providers_mod = @import("providers.zig");
const device_trust = @import("../../device/trust.zig");
const device_rotation = @import("../../device/rotation.zig");
const identity_mod = @import("../../device/identity.zig");
const policy_mod = @import("../../device/policy.zig");
const pruneRecent = @import("recent.zig").pruneRecent;
const gossip = @import("gossip.zig").Gossip(Node);
const relay_service = @import("relay_service.zig").Relay(Node);

/// Bounds on values peers can STORE here. Without them any peer could fill
/// our memory with arbitrary values.
pub const StoreLimits = struct {
    max_value_len: usize = rpc.max_stored_value_len,
    max_total_bytes: usize = 64 * 1024 * 1024,
    max_keys: usize = 100_000,
};

pub const Node = struct {
    allocator: std.mem.Allocator,
    manager: *network.manager.ConnectionManager,
    routing_table: kbucket.RoutingTable,
    swarm_key: []const u8,
    storage: std.AutoHashMapUnmanaged(id.NodeID, []u8),
    mutex: sync.Mutex = .{},
    /// Set by request threads when an inbound PING proves we are reachable.
    is_public: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    handlers_wg: sync.WaitGroup = .{},
    handlers_mutex: sync.Mutex = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    active_handlers: usize = 0,
    /// Bound on every blocking step of a DHT RPC, in both directions, so a
    /// peer that accepts a stream and goes silent cannot stall a lookup or
    /// pin a request thread.
    rpc_timeout_ms: u32 = 10_000,
    /// Blocks served to peers via GET_BLOCK. Null on nodes without storage.
    block_store: ?*StorageEngine = null,
    /// Where revocations from peers are recorded. Without a store a node
    /// refuses revocation messages instead of ignoring them silently.
    trust_store: ?*device_trust.Store = null,
    /// Answers GET_SHARES. Null on nodes that share nothing: they reply
    /// with an empty listing.
    share_source: ?ShareSource = null,
    /// Answers GET_NODE_INFO; set by the node (root.zig).
    info_source: ?InfoSource = null,
    /// Answers GET_DERIVED. Null: this device derives nothing, and says it
    /// does not hold the file, so the asker goes on to another.
    derived_source: ?DerivedSource = null,
    /// Answers GET_SWARM with the swarm folder's manifest. Null: an empty
    /// manifest.
    swarm_source: ?ShareSource = null,
    /// Told about an accepted swarm key rotation (key, epoch). Without one
    /// the node refuses rotations.
    rotation_sink: ?RotationSink = null,
    /// This device's current key epoch (config node.swarm_epoch).
    /// Runtime writers must use setSwarmEpoch; guarded by rotation_mutex.
    swarm_epoch: u64 = 0,
    rotation_mutex: sync.Mutex = .{},
    /// Human name sent with SHARES (config node.nickname).
    nickname: []const u8 = "",
    /// The roles this node announces in every PING and PONG (rpc.Roles):
    /// swarm backup, metered network. Root.zig keeps them current.
    local_roles: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Each peer's announced roles (the PING/PONG trailing byte), keyed by
    /// node ID; the peer least recently heard makes room. Guarded by
    /// `mutex`.
    peer_roles: PeerRoles = .{},
    /// Told about a revocation applied here (the revoked device's ID), so
    /// it leaves every registry that lists it (e.g. cluster/holders.zig).
    revocation_sink: ?RevocationSink = null,
    /// This node's Ed25519 identity, used to sign revocations it pushes.
    device_identity: ?identity_mod.Identity = null,
    store_limits: StoreLimits = .{},
    /// Sum of value lengths in `storage`. Guarded by `mutex`.
    stored_bytes: usize = 0,
    /// Who holds content for which key. Guarded by `mutex`.
    providers: providers_mod.ProviderStore = .{},
    /// Streams this node is piping between two other devices.
    active_relays: std.atomic.Value(u32) = .init(0),
    /// Devices no relay reached lately -> when to try again (ms). Guarded
    /// by `mutex`.
    relay_misses: std.AutoHashMapUnmanaged(id.NodeID, i64) = .empty,
    /// Devices this one depends on to reach the rest: its bootstrap peers and
    /// the relays it went through. Redialed without backoff when lost
    /// (reconnect.zig). Guarded by `mutex`; the oldest is replaced.
    anchors: [max_anchors]?id.NodeID = .{null} ** max_anchors,
    next_anchor: usize = 0,
    /// Devices revoked since the maintenance loop last looked (node and device
    /// IDs), so it forgets them (reconnect.zig). Guarded by `mutex`;
    /// bounded, the oldest is dropped.
    revoked_queue: [max_revoked_queue]?id.NodeID = .{null} ** max_revoked_queue,
    next_revoked: usize = 0,
    /// Per peer device: the member list last sent to it, so pings don't
    /// re-send an unchanged list. Guarded by `mutex`.
    admit_sent: std.AutoHashMapUnmanaged(id.NodeID, AdmitSent) = .empty,
    /// The swarm's signed settings (copies, who accepts); spread like
    /// membership, only to peers that haven't acknowledged the current set.
    policy: ?*policy_mod.Policy = null,
    /// Per peer: the policy digest it last acknowledged in full. Guarded by
    /// `mutex`.
    policy_sent: std.AutoHashMapUnmanaged(id.NodeID, u64) = .empty,
    /// Told when a POLICY record changed the policy (the keeper wakes).
    on_policy_change: ?struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void } = null,

    discovery_dials: std.AutoHashMapUnmanaged(id.NodeID, i64) = .empty,

    pub const max_handlers = 256;
    pub const max_recent_peers = @import("recent.zig").max_recent_peers;
    pub const max_anchors = 8;
    /// How long a role announcement counts without being heard again
    /// (peers ping every minute or so; a few missed rounds, not a re-join).
    pub const role_fresh_ms: i64 = 15 * std.time.ms_per_min;
    pub const max_revoked_queue = 16;

    /// Queues `peer` (a revoked device's node or device ID) for the
    /// maintenance loop to forget.
    pub fn noteRevoked(self: *Node, peer: id.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.revoked_queue[self.next_revoked] = peer;
        self.next_revoked = (self.next_revoked + 1) % max_revoked_queue;
    }

    /// Moves the queued revoked IDs into `out` and empties the queue.
    pub fn takeRevoked(self: *Node, out: *[max_revoked_queue]id.NodeID) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (&self.revoked_queue) |*slot| if (slot.*) |peer| {
            out[n] = peer;
            n += 1;
            slot.* = null;
        };
        return n;
    }

    /// `peer`'s slot among the anchors, or null. Caller holds `mutex`.
    fn anchorIndexLocked(self: *const Node, peer: id.NodeID) ?usize {
        for (self.anchors, 0..) |a, i| if (a) |known| if (known.eql(peer)) return i;
        return null;
    }

    /// Records `peer` as an anchor (see `anchors`).
    pub fn noteAnchor(self: *Node, peer: id.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.anchorIndexLocked(peer) != null) return;
        self.anchors[self.next_anchor] = peer;
        self.next_anchor = (self.next_anchor + 1) % max_anchors;
    }

    pub fn isAnchor(self: *Node, peer: id.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.anchorIndexLocked(peer) != null;
    }

    /// Forgets which devices no relay reached: failures from a time this
    /// device was cut off from its relays say nothing about them.
    pub fn forgetRelayMisses(self: *Node) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.relay_misses.clearRetainingCapacity();
    }

    /// The anchors as they are now: what a sort compares by must not change
    /// under it.
    pub const AnchorSet = struct {
        ids: [max_anchors]?id.NodeID,

        pub fn has(self: AnchorSet, peer: id.NodeID) bool {
            for (self.ids) |a| if (a) |known| if (known.eql(peer)) return true;
            return false;
        }
    };

    pub fn anchorSet(self: *Node) AnchorSet {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .ids = self.anchors };
    }

    /// Copies the anchors into `out`; returns how many.
    pub fn copyAnchors(self: *Node, out: *[max_anchors]id.NodeID) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.anchors) |a| if (a) |known| {
            out[n] = known;
            n += 1;
        };
        return n;
    }

    /// Produces this node's share listing (an encoded dir block, owned by
    /// the caller) on demand. Type-erased so the DHT does not depend on the
    /// filesystem layer that implements it.
    pub const ShareSource = struct {
        ctx: *anyopaque,
        listFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
        /// The swarm manifest's digest (GET_SWARM answers nothing when the
        /// asker has the same).
        digestFn: ?*const fn (ctx: *anyopaque) [32]u8 = null,
        /// Told that a device has another swarm manifest than this one.
        newsFn: ?*const fn (ctx: *anyopaque) void = null,
    };

    /// Answers GET_NODE_INFO (node_info.zig): the encoded info,
    /// caller-owned.
    pub const InfoSource = struct {
        ctx: *anyopaque,
        infoFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
    };

    /// Answers GET_DERIVED: what this device makes of the file `cid` for
    /// `kind` (a number the layer above defines). `trusted`: the asker is
    /// a device this one trusts, so work may be done for it. Type-erased
    /// like ShareSource.
    pub const DerivedSource = struct {
        ctx: *anyopaque,
        answerFn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, trusted: bool, cid: [32]u8, kind: u8) anyerror!DerivedAnswer,
    };

    /// What a device says to GET_DERIVED (rpc.DerivedStatus).
    pub const DerivedAnswer = union(enum) {
        /// The derived bytes, 1..rpc.max_derived_len of them, owned by
        /// whoever receives the answer (the allocator it passed).
        found: []u8,
        not_held,
        /// Nothing can be made; the reason, as the layer above numbers it.
        none: u8,
        busy,
        unknown_kind,
    };

    /// A peer's DERIVED, as `fetchDerived` returns it.
    pub const DerivedReply = DerivedAnswer;

    /// `none` when the source fails: 3 is "it could not be read" in the
    /// one numbering there is (fs/thumb_store.zig Reason.decode_failed).
    const derived_failed: u8 = 3;

    pub const RotationSink = struct {
        ctx: *anyopaque,
        /// Persist and adopt the new key (restarting the node). Called
        /// from a request thread after the rotation was verified.
        applyFn: *const fn (ctx: *anyopaque, new_key: [32]u8, epoch: u64) void,
    };

    /// Told about an honored revocation (its device ID).
    pub const RevocationSink = struct {
        ctx: *anyopaque,
        /// `transport_key`: the device's pinned one, read before removal.
        revokedFn: *const fn (ctx: *anyopaque, device_id: id.NodeID, transport_key: ?[32]u8) void,
    };

    /// Peers' announced roles, bounded: at most max_peer_roles devices,
    /// the least recently heard making room.
    pub const PeerRoles = struct {
        entries: [max_peer_roles]RoleEntry = undefined,
        count: usize = 0,

        pub const max_peer_roles = 256;
        const RoleEntry = struct { id: id.NodeID, roles: u8, swarm: [32]u8, heard_ms: i64 };
    };

    /// Turns one announced role bit (rpc.Roles) on or off. The next PING
    /// or PONG tells peers.
    pub fn setRole(self: *Node, bit: u8, on: bool) void {
        // One step: roles are set from several threads (the node's start,
        // the network watcher).
        _ = if (on) self.local_roles.fetchOr(bit, .acq_rel) else self.local_roles.fetchAnd(~bit, .acq_rel);
    }

    fn announcedRoles(self: *Node) u8 {
        return self.local_roles.load(.monotonic);
    }

    /// Records what an authenticated peer said about itself (PING or PONG
    /// heard): its roles and its swarm manifest digest.
    pub fn recordPeerRoles(self: *Node, peer: id.NodeID, roles: u8, swarm: [32]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.recordPeerRolesLocked(peer, roles, swarm, sync.monotonicMillis());
        self.manager.setPeerResting(peer, roles & rpc.Roles.resting != 0);
    }

    /// How long a resting peer is left alone after it was heard.
    pub const resting_quiet_ms: i64 = 110 * std.time.ms_per_s;

    /// Whether `peer` rests and was heard lately: routine questions wait.
    pub fn leaveAlone(self: *Node, peer: id.NodeID) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = sync.monotonicMillis();
        for (self.peer_roles.entries[0..self.peer_roles.count]) |e| {
            if (e.id.eql(peer)) return e.roles & rpc.Roles.resting != 0 and now - e.heard_ms < resting_quiet_ms;
        }
        return false;
    }

    fn recordPeerRolesLocked(self: *Node, peer: id.NodeID, roles: u8, swarm: [32]u8, now: i64) void {
        for (self.peer_roles.entries[0..self.peer_roles.count]) |*e| {
            if (e.id.eql(peer)) {
                e.roles = roles;
                e.swarm = swarm;
                e.heard_ms = now;
                return;
            }
        }
        if (self.peer_roles.count < PeerRoles.max_peer_roles) {
            self.peer_roles.entries[self.peer_roles.count] = .{ .id = peer, .roles = roles, .swarm = swarm, .heard_ms = now };
            self.peer_roles.count += 1;
            return;
        }
        // Full: the peer least recently heard makes room.
        var victim: usize = 0;
        for (self.peer_roles.entries, 0..) |e, i| {
            if (e.heard_ms < self.peer_roles.entries[victim].heard_ms) victim = i;
        }
        self.peer_roles.entries[victim] = .{ .id = peer, .roles = roles, .swarm = swarm, .heard_ms = now };
    }

    /// A peer's announced roles, or null when it hasn't been heard since
    /// this node started.
    pub fn peerRoles(self: *Node, peer: id.NodeID) ?u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.peer_roles.entries[0..self.peer_roles.count]) |e| {
            if (e.id.eql(peer)) return e.roles;
        }
        return null;
    }

    /// Copies announced role holders, including peers reachable only by relay.
    pub fn copyPeersWithRole(self: *Node, bit: u8, out: []id.NodeID) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = sync.monotonicMillis();
        var n: usize = 0;
        for (self.peer_roles.entries[0..self.peer_roles.count]) |e| {
            if (n == out.len) break;
            if (e.roles & bit == 0) continue;
            // Heard lately: a device that re-joined announces under its new
            // ID, and its old one must stop being listed.
            if (now - e.heard_ms > role_fresh_ms) continue;
            out[n] = e.id;
            n += 1;
        }
        return n;
    }

    /// The swarm manifest digest a peer last announced, or null when it
    /// hasn't been heard (or has no swarm folder).
    pub fn peerSwarmDigest(self: *Node, peer: id.NodeID) ?[32]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.peer_roles.entries[0..self.peer_roles.count]) |e| {
            if (e.id.eql(peer)) return if (std.mem.eql(u8, &e.swarm, &rpc.no_swarm)) null else e.swarm;
        }
        return null;
    }

    /// This node's swarm manifest digest, for its PINGs and PONGs.
    fn announcedSwarm(self: *Node) [32]u8 {
        const source = self.swarm_source orelse return rpc.no_swarm;
        const f = source.digestFn orelse return rpc.no_swarm;
        return f(source.ctx);
    }

    /// Copies up to `out.len` known peer IDs (the routing table).
    pub fn copyPeerIDs(self: *Node, out: []id.NodeID) usize {
        const peers = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk self.routing_table.getAllPeers() catch return 0;
        };
        defer self.routing_table.allocator.free(peers);
        const n = @min(peers.len, out.len);
        for (peers[0..n], out[0..n]) |p, *o| o.* = p.id;
        return n;
    }

    pub fn init(allocator: std.mem.Allocator, manager: *network.manager.ConnectionManager, swarm_key: []const u8) Node {
        return .{
            .allocator = allocator,
            .manager = manager,
            .routing_table = kbucket.RoutingTable.init(allocator, manager.node_id),
            .swarm_key = swarm_key,
            .storage = .empty,
            .mutex = .{},
            .is_public = std.atomic.Value(bool).init(false),
            .handlers_wg = .{},
        };
    }

    /// mDNS announcements are unauthenticated, so a new peer is only added
    /// after we dial it (the handshake proves the ID) and it answers a PING.
    pub fn onDiscovery(self: *Node, peer_id: id.NodeID, addr: network.Address) void {
        if (peer_id.eql(self.manager.node_id)) return;
        if (local_addrs.classify(addr) == .invalid) return;
        if (!addr.isLoopback() and !local_addrs.onLink(addr)) return;
        if (self.stopping.load(.acquire)) return;
        if (self.manager.existingConnection(peer_id)) |conn| {
            conn.deinit();
            return;
        }
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.routing_table.contains(peer_id)) return;
            const now = sync.monotonicMillis();
            pruneRecent(&self.discovery_dials, now);
            if (self.discovery_dials.contains(peer_id)) return;
            if (self.discovery_dials.count() >= max_recent_peers) return;
            self.discovery_dials.put(self.allocator, peer_id, now + 30_000) catch return;
        }

        const conn = self.manager.connectToPeer(addr, self.swarm_key, peer_id) catch return;
        defer conn.deinit();
        self.ping(conn) catch {};
    }

    fn pingLruAndEvict(self: *Node, lru: kbucket.PeerInfo) void {
        if (self.manager.connectToPeerMulti(lru.addresses[0..lru.addrs_count], self.swarm_key, lru.id)) |conn| {
            defer conn.deinit();
            self.ping(conn) catch {
                self.mutex.lock();
                self.routing_table.markDisconnected(lru.id);
                self.mutex.unlock();
            };
        } else |_| {
            self.mutex.lock();
            self.routing_table.markDisconnected(lru.id);
            self.mutex.unlock();
        }
    }

    pub fn checkReachability(self: *Node, conn: network.Connection) !void {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .DIAL_BACK = .{ .port = self.manager.bound_port } },
        };
        try msg.send(self.allocator, stream);
        // We don't wait for a response on this stream.
        // We wait for an INCOMING connection on our listen port.
    }

    /// Stops admission before waiting, so repeated drains are safe.
    pub fn drainHandlers(self: *Node) void {
        self.handlers_mutex.lock();
        self.stopping.store(true, .release);
        self.handlers_mutex.unlock();
        self.handlers_wg.wait();
    }

    fn startHandler(self: *Node) bool {
        self.handlers_mutex.lock();
        defer self.handlers_mutex.unlock();
        if (self.stopping.load(.acquire) or self.active_handlers >= max_handlers) return false;
        self.active_handlers += 1;
        self.handlers_wg.start();
        return true;
    }

    fn finishHandler(self: *Node) void {
        self.handlers_mutex.lock();
        self.active_handlers -= 1;
        self.handlers_mutex.unlock();
        self.handlers_wg.finish();
    }

    pub fn deinit(self: *Node) void {
        self.drainHandlers();

        self.mutex.lock();
        defer self.mutex.unlock();
        self.routing_table.deinit();
        var it = self.storage.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.value_ptr.*);
        }
        self.storage.deinit(self.allocator);
        self.providers.deinit(self.allocator);
        self.relay_misses.deinit(self.allocator);
        self.admit_sent.deinit(self.allocator);
        self.policy_sent.deinit(self.allocator);
        self.discovery_dials.deinit(self.allocator);
    }

    /// This device's addresses on every network it's on, to announce.
    fn announced(self: *Node) rpc.Announced {
        var a: rpc.Announced = .{};
        if (self.manager.bound_port == 0) return a;
        a.count = std.math.cast(u8, local_addrs.list(&a.addrs, self.manager.bound_port)) orelse 0;
        return a;
    }

    pub fn ping(self: *Node, conn: network.Connection) !void {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .PING = .{ .port = self.manager.bound_port, .announced = self.announced(), .roles = self.announcedRoles(), .swarm = self.announcedSwarm() } },
        };

        try msg.send(self.allocator, stream);

        // Wait for PONG
        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);
        if (response.payload != .PONG) return error.InvalidResponse;

        // Record the ID the handshake authenticated, not the claimed one.
        const peer_id = conn.getRemoteNodeID();
        if (!response.sender_id.eql(peer_id)) return error.PeerIdMismatch;
        self.recordPeerRoles(peer_id, response.payload.PONG.roles, response.payload.PONG.swarm);

        var info = kbucket.PeerInfo{
            .id = peer_id,
            .last_seen = sync.timestamp(),
        };
        // The socket's IP with the port the peer listens on: when the peer
        // opened this connection, its source port is a random one.
        // Relayed: no address of the peer's own; it announces its own.
        var address = conn.getPeerAddress();
        if (response.payload.PONG.port) |port| if (port != 0) address.setPort(port);
        if (!conn.getPeerAddress().isUnspecified() and local_addrs.classify(address) != .invalid)
            _ = info.addAddressFrom(address, .observed, info.last_seen);
        for (response.payload.PONG.announced.slice()) |addr| {
            if (acceptAnnounced(addr, conn.getPeerAddress())) _ = info.addAddressFrom(addr, .announced, info.last_seen);
        }
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            _ = try self.routing_table.addPeer(info);
        }

        // Outbound connections are the natural propagation point: every
        // PONG we just verified is an authenticated peer that can now hear
        // which devices we stopped trusting.
        if (self.trust_store) |trust| {
            if (trust.revocationCount() > 0) {
                _ = gossip.pushRevocations(self, conn) catch {};
            }
            // And which devices belong to the swarm: pairing with one member
            // makes a device a member everywhere.
            if (trust.count() > 0) _ = gossip.pushAdmissions(self, conn) catch {};
            // And the swarm's settings, only when this peer lacks some.
            _ = gossip.pushPolicy(self, conn) catch {};
        }
    }

    /// Stores `value` at the K closest peers to `key`. Fails unless at least
    /// one peer acknowledged keeping it.
    pub fn store(self: *Node, key: id.NodeID, value: []const u8) !void {
        if (try self.storeReplicated(key, value) == 0) return error.StoreFailed;
    }

    /// Stores `value` at the K closest peers to `key` and returns how many
    /// acknowledged keeping it (sent but unacknowledged STOREs do not count).
    pub fn storeReplicated(self: *Node, key: id.NodeID, value: []const u8) !usize {
        // Ensure we know about the closest nodes
        try self.lookup(key);

        const closest = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk try self.routing_table.getClosestPeers(key, kbucket.K);
        };
        defer self.allocator.free(closest);

        // Our own ID is never in the routing table, so every target is remote.
        var acked: usize = 0;
        for (closest) |peer| {
            self.sendStore(peer.addresses[0..peer.addrs_count], key, value, peer.id) catch |err| {
                std.debug.print("Failed to store at {x}: {any}\n", .{ peer.id.bytes[0..4], err });
                continue;
            };
            acked += 1;
        }
        return acked;
    }

    /// Stores a value locally, within `store_limits`.
    pub fn localStore(self: *Node, key: id.NodeID, value: []const u8) !void {
        const limits = self.store_limits;
        if (value.len > limits.max_value_len) return error.ValueTooLarge;

        self.mutex.lock();
        defer self.mutex.unlock();

        const existing = self.storage.get(key);
        if (existing == null and self.storage.count() >= limits.max_keys) return error.StorageFull;
        const old_len = if (existing) |old| old.len else 0;
        const new_total = self.stored_bytes - old_len + value.len;
        if (new_total > limits.max_total_bytes) return error.StorageFull;

        const v_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v_copy);
        const res = try self.storage.getOrPut(self.allocator, key);
        if (res.found_existing) {
            self.allocator.free(res.value_ptr.*);
        }
        res.value_ptr.* = v_copy;
        self.stored_bytes = new_total;
    }

    /// Registers this node as a provider of `key` with the K closest peers
    /// and returns how many acknowledged it.
    pub fn addProvider(self: *Node, key: id.NodeID) !usize {
        try self.lookup(key);
        const closest = try self.closestPeers(key);
        defer self.allocator.free(closest);

        var acked: usize = 0;
        for (closest) |peer| {
            self.sendAddProvider(peer, key) catch |err| {
                std.debug.print("Failed to announce provider to {x}: {any}\n", .{ peer.id.bytes[0..4], err });
                continue;
            };
            acked += 1;
        }
        return acked;
    }

    /// Refreshes the routing view for `key` and returns the K closest peers
    /// (caller-owned). Used both to replicate values and to choose holders.
    pub fn closestFor(self: *Node, key: id.NodeID) ![]kbucket.PeerInfo {
        try self.lookup(key);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.routing_table.getClosestPeers(key, kbucket.K);
    }

    /// Returns up to providers.max_per_key other nodes holding content for
    /// `key` (caller-owned): known locally plus those the K closest peers
    /// report.
    pub fn findProviders(self: *Node, key: id.NodeID) ![]id.NodeID {
        var found: std.ArrayList(id.NodeID) = .empty;
        errdefer found.deinit(self.allocator);

        {
            var local: [providers_mod.max_per_key]id.NodeID = undefined;
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.providers.get(key, sync.timestamp(), &local)) |p| {
                try self.appendProvider(&found, p);
            }
        }

        try self.lookup(key);
        const closest = try self.closestPeers(key);
        defer self.allocator.free(closest);

        for (closest) |peer| {
            if (found.items.len >= providers_mod.max_per_key) break;
            const remote = self.queryProviders(peer, key) catch continue;
            defer self.allocator.free(remote);
            for (remote) |p| {
                if (found.items.len >= providers_mod.max_per_key) break;
                try self.appendProvider(&found, p);
            }
        }
        return found.toOwnedSlice(self.allocator);
    }

    fn appendProvider(self: *Node, list: *std.ArrayList(id.NodeID), provider: id.NodeID) !void {
        if (provider.eql(self.manager.node_id)) return;
        for (list.items) |p| {
            if (p.eql(provider)) return;
        }
        try list.append(self.allocator, provider);
    }

    fn closestPeers(self: *Node, key: id.NodeID) ![]kbucket.PeerInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.routing_table.getClosestPeers(key, kbucket.K);
    }

    fn sendAddProvider(self: *Node, peer: kbucket.PeerInfo, key: id.NodeID) !void {
        const conn = try self.manager.connectToPeerMulti(peer.addresses[0..peer.addrs_count], self.swarm_key, peer.id);
        defer conn.deinit();
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .ADD_PROVIDER = .{ .key = key } } };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);
        switch (response.payload) {
            .STORE_ACK => |ack| if (!ack.stored) return error.StoreRejected,
            else => return error.InvalidResponse,
        }
    }

    /// Returns the providers `peer` knows for `key` (caller-owned).
    fn queryProviders(self: *Node, peer: kbucket.PeerInfo, key: id.NodeID) ![]const id.NodeID {
        const conn = try self.manager.connectToPeerMulti(peer.addresses[0..peer.addrs_count], self.swarm_key, peer.id);
        defer conn.deinit();
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .GET_PROVIDERS = .{ .key = key } } };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        switch (response.payload) {
            // Ownership of the list moves to the caller.
            .PROVIDERS => |p| return p.providers,
            else => {
                response.deinit(self.allocator);
                return error.InvalidResponse;
            },
        }
    }

    fn lookupValueWorker(node: *Node, state: *lookup_mod.LookupState, peer: kbucket.PeerInfo, target: id.NodeID, result_ptr: *?[]u8, result_mutex: *sync.Mutex) void {
        const candidate = node.lookupCandidate(peer);
        var via: ?network.Address = null;
        const result_or_err = node.sendFindValue(candidate.peer.addresses[0..candidate.peer.addrs_count], target, peer.id, &via);
        if (result_or_err) |result| {
            // Successful response, verify peer
            var p_updates = kbucket.PeerInfo{ .id = peer.id, .last_seen = sync.timestamp() };
            if (via) |addr| _ = p_updates.addAddressFrom(addr, .observed, p_updates.last_seen);
            node.addVerifiedPeer(p_updates);

            switch (result) {
                .value => |v| {
                    // Found it!
                    result_mutex.lock();
                    if (result_ptr.* == null) {
                        result_ptr.* = v;
                    } else {
                        node.allocator.free(v);
                    }
                    result_mutex.unlock();
                    state.stop();
                },
                .closer_peers => |closer| {
                    defer node.allocator.free(closer);
                    state.reportReply(peer.id, closer) catch {};
                    // NOTE: Hearsay peers not added to RT.
                },
            }
        } else |_| {
            state.reportFailure(peer.id);
            node.mutex.lock();
            defer node.mutex.unlock();
            if (candidate.tried_known) node.routing_table.markDisconnected(peer.id);
        }
    }

    pub fn lookupValue(self: *Node, target: id.NodeID) !?[]u8 {
        // Check local storage first
        const initial_peers = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.storage.get(target)) |val| return try self.allocator.dupe(u8, val);
            break :blk try self.routing_table.getClosestPeers(target, kbucket.K);
        };
        defer self.allocator.free(initial_peers);

        var state = try lookup_mod.LookupState.init(self.allocator, target, initial_peers);
        defer state.deinit();

        // Workers write through pointers to these locals. runLookup joins
        // every worker it starts, so none can outlive this frame.
        var result: ?[]u8 = null;
        var result_mutex = sync.Mutex{};
        errdefer if (result) |v| self.allocator.free(v);
        try self.runLookup(&state, lookupValueWorker, .{ target, &result, &result_mutex });
        return result;
    }

    /// Asks peers, up to Alpha at once, until `state` has no more to ask;
    /// every worker is joined before it returns. Each goes on to the next
    /// peer by itself, so one that doesn't answer holds up nobody else.
    fn runLookup(self: *Node, state: *lookup_mod.LookupState, comptime worker: anytype, extra_args: anytype) !void {
        if (state.best_peers.items.len == 0) return;
        const Run = struct {
            node: *Node,
            state: *lookup_mod.LookupState,
            extra: @TypeOf(extra_args),

            fn ask(run: *const @This(), _: usize) void {
                while (run.state.takeNext()) |peer| {
                    if (peer.id.eql(run.node.manager.node_id)) {
                        run.state.reportFailure(peer.id);
                        continue;
                    }
                    @call(.auto, worker, .{ run.node, run.state, peer } ++ run.extra);
                }
            }
        };
        const run = Run{ .node = self, .state = state, .extra = extra_args };
        sync.parallelFor(lookup_mod.Alpha, lookup_mod.Alpha, &run, Run.ask);
        // Every worker is joined: nobody else touches `state`.
        if (state.failure) |err| return err;
    }

    /// Sends STORE and waits for the peer's STORE_ACK.
    pub fn sendStore(self: *Node, addresses: []const network.Address, key: id.NodeID, value: []const u8, peer_id: ?id.NodeID) !void {
        const conn = try self.manager.connectToPeerMulti(addresses, self.swarm_key, peer_id);
        defer conn.deinit();

        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .STORE = .{ .key = key, .value = value } },
        };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);
        switch (response.payload) {
            .STORE_ACK => |ack| if (!ack.stored) return error.StoreRejected,
            else => return error.InvalidResponse,
        }
    }

    /// Asks `conn`'s peer for a block. Returns the caller-owned block bytes,
    /// or null if the peer does not hold it. The bytes are NOT verified here;
    /// StorageEngine.put checks them against the CID.
    pub fn fetchBlock(self: *Node, conn: network.Connection, cid: [32]u8) !?[]u8 {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .GET_BLOCK = .{ .cid = cid } },
        };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        switch (response.payload) {
            // Ownership of the data moves to the caller; nothing else to free.
            .BLOCK => |b| return @constCast(b.data),
            else => {
                response.deinit(self.allocator);
                return error.InvalidResponse;
            },
        }
    }

    pub const SharesReply = struct {
        nickname: []u8,
        /// Encoded dir block; validate with codec.decode.
        listing: []u8,
    };

    /// Asks `conn`'s peer which folders it shares. Both slices of the reply
    /// are owned by the caller (allocated with the node's allocator).
    pub fn fetchShares(self: *Node, conn: network.Connection) !SharesReply {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .GET_SHARES = {} },
        };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        switch (response.payload) {
            .SHARES => |p| return .{ .nickname = @constCast(p.nickname), .listing = @constCast(p.listing) },
            else => {
                response.deinit(self.allocator);
                return error.InvalidResponse;
            },
        }
    }

    /// Asks `conn`'s peer for its swarm folder manifest (caller-owned,
    /// allocated with the node's allocator; validate by merging it).
    /// The peer's swarm manifest, or empty when it is the same as `have`
    /// (the digest of the asker's).
    pub fn fetchSwarm(self: *Node, conn: network.Connection, have: [32]u8) ![]u8 {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);
        const msg = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .GET_SWARM = .{ .have = have } } };
        try msg.send(self.allocator, stream);
        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        switch (response.payload) {
            .SWARM => |p| return @constCast(p.manifest),
            else => {
                response.deinit(self.allocator);
                return error.InvalidResponse;
            },
        }
    }

    pub const AdmitSent = struct {
        digest: u64,
        at: i64,
        /// The peer took every vouch.
        complete: bool,

        /// Seconds before the same list is sent again: rarely once taken (a
        /// peer may have lost its store), sooner when some were refused.
        pub fn retryAfter(self: AdmitSent) i64 {
            return if (self.complete) 6 * 60 * 60 else 10 * 60;
        }
    };

    // Returns either the value (allocated) or closer peers (allocated)
    pub const FindValueResult = union(enum) {
        value: []u8,
        closer_peers: []kbucket.PeerInfo,
    };

    pub fn sendFindValue(self: *Node, addresses: []const network.Address, key: id.NodeID, peer_id: ?id.NodeID, via: *?network.Address) !FindValueResult {
        via.* = null;
        const conn = try self.manager.connectToPeerMulti(addresses, self.swarm_key, peer_id);
        defer conn.deinit();
        via.* = matchingAddress(conn.getPeerAddress(), addresses);

        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .FIND_VALUE = .{ .key = key } },
        };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);

        switch (response.payload) {
            .FIND_VALUE_RESPONSE => |p| {
                switch (p) {
                    .value => |v| {
                        return FindValueResult{ .value = try self.allocator.dupe(u8, v) };
                    },
                    .closer_peers => |peers| {
                        const peers_copy = try self.allocator.alloc(kbucket.PeerInfo, peers.len);
                        @memcpy(peers_copy, peers);
                        return FindValueResult{ .closer_peers = peers_copy };
                    },
                }
            },
            else => return error.InvalidResponse,
        }
    }

    const LookupCandidate = struct { peer: kbucket.PeerInfo, tried_known: bool };

    fn lookupCandidate(self: *Node, hearsay: kbucket.PeerInfo) LookupCandidate {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.routing_table.getPeer(hearsay.id)) |known| {
            var merged = known;
            // Do not replace known addresses while constructing the dial list.
            for (hearsay.addresses[0..hearsay.addrs_count]) |addr| {
                if (merged.addrs_count == kbucket.MAX_PEER_ADDRESSES) break;
                _ = merged.addAddressFrom(addr, .hearsay, hearsay.last_seen);
            }
            return .{ .peer = merged, .tried_known = known.addrs_count > 0 };
        }
        return .{ .peer = hearsay, .tried_known = false };
    }

    fn addVerifiedPeer(self: *Node, peer: kbucket.PeerInfo) void {
        if (peer.addrs_count == 0) return;
        var lru_to_ping: ?kbucket.PeerInfo = null;
        {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.routing_table.addPeer(peer)) |added| {
                if (!added) {
                    lru_to_ping = self.routing_table.getLRU(peer.id);
                }
            } else |err| {
                std.debug.print("Failed to add verified peer to routing table: {any}\n", .{err});
            }
        }

        if (lru_to_ping) |lru| {
            self.pingLruAndEvict(lru);
        }
    }

    /// The periodic lookup: a resting phone knows nobody the others don't.
    fn lookupNodeWorkerPolite(node: *Node, state: *lookup_mod.LookupState, peer: kbucket.PeerInfo, target: id.NodeID) void {
        if (node.leaveAlone(peer.id)) return state.reportReply(peer.id, &.{}) catch {};
        lookupNodeWorker(node, state, peer, target);
    }

    fn lookupNodeWorker(node: *Node, state: *lookup_mod.LookupState, peer: kbucket.PeerInfo, target: id.NodeID) void {
        // std.debug.print("Lookup: [{x}] Querying peer {x}\n", .{ target.bytes[0..4], peer.id.bytes[0..4] });

        const candidate = node.lookupCandidate(peer);
        var via: ?network.Address = null;
        if (node.sendFindNode(candidate.peer.addresses[0..candidate.peer.addrs_count], target, peer.id, &via)) |closer_peers| {
            // std.debug.print("Lookup: [{x}] Peer {x} replied with {d} peers\n", .{ target.bytes[0..4], peer.id.bytes[0..4], closer_peers.len });
            defer node.allocator.free(closer_peers);
            state.reportReply(peer.id, closer_peers) catch {};

            // We successfully contacted 'peer'. Update it in our routing table.
            var p_updates = kbucket.PeerInfo{ .id = peer.id, .last_seen = sync.timestamp() };
            if (via) |addr| _ = p_updates.addAddressFrom(addr, .observed, p_updates.last_seen);
            node.addVerifiedPeer(p_updates);

            // NOTE: We do NOT add closer_peers to the routing table anymore (Hearsay).
            // They will be added only if we query them and they reply.
        } else |_| {
            // std.debug.print("Lookup: [{x}] Failed to contact {x}: {any}. Removing from table.\n", .{ target.bytes[0..4], peer.id.bytes[0..4], err });
            state.reportFailure(peer.id);
            node.mutex.lock();
            defer node.mutex.unlock();
            if (candidate.tried_known) node.routing_table.markDisconnected(peer.id);
        }
    }

    pub fn lookup(self: *Node, target: id.NodeID) !void {
        const initial_peers = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk try self.routing_table.getClosestPeers(target, kbucket.K);
        };
        defer self.allocator.free(initial_peers);

        var state = try lookup_mod.LookupState.init(self.allocator, target, initial_peers);
        defer state.deinit();

        try self.runLookup(&state, lookupNodeWorkerPolite, .{target});
    }

    pub fn sendFindNode(self: *Node, addresses: []const network.Address, target: id.NodeID, peer_id: ?id.NodeID, via: *?network.Address) ![]kbucket.PeerInfo {
        via.* = null;
        const conn = try self.manager.connectToPeerMulti(addresses, self.swarm_key, peer_id);
        defer conn.deinit();
        via.* = matchingAddress(conn.getPeerAddress(), addresses);

        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);

        const msg = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .FIND_NODE = .{ .target = target } },
        };
        try msg.send(self.allocator, stream);

        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);

        switch (response.payload) {
            .FIND_NODE_RESPONSE => |p| {
                const peers = try self.allocator.alloc(kbucket.PeerInfo, p.closer_peers.len);
                @memcpy(peers, p.closer_peers);
                return peers;
            },
            else => return error.InvalidResponse,
        }
    }

    pub fn refreshBuckets(self: *Node) !void {
        const now = sync.timestamp();
        var i: usize = 0;
        while (i < 256) : (i += 1) {
            if (self.stopping.load(.acquire) or !self.manager.running.load(.acquire)) return;
            var needs_refresh = false;
            {
                self.mutex.lock();
                const bucket = &self.routing_table.buckets[i];
                if (now - bucket.last_updated > 3600) {
                    needs_refresh = true;
                }
                self.mutex.unlock();
            }

            if (needs_refresh) {
                // std.debug.print("Refreshing bucket {d}...\n", .{i});
                const target = self.manager.node_id.randomIdInBucket(i);
                self.lookup(target) catch |err| {
                    std.debug.print("Error refreshing bucket {d}: {any}\n", .{ i, err });
                };
            }
        }
    }

    // ---- Relaying (relay_service.zig) ----

    /// Streams one node pipes at once.
    pub const max_relays = 32;
    /// After no relay reached a device (usually: it's off), dials to it
    /// don't ask relays again for this long.
    pub const relay_retry_ms: i64 = 60_000;
    /// Bound on a relay setting a connection up (it may dial the target).
    pub const relay_setup_timeout_ms: u32 = 15_000;

    // ---- Membership news (gossip.zig) and relaying (relay_service.zig) ----

    pub fn sweepRevocations(self: *Node, sample: usize) !usize {
        return gossip.sweepRevocations(self, sample);
    }

    pub fn sendRevoke(self: *Node, conn: network.Connection, device_id: id.NodeID) !bool {
        return gossip.sendRevoke(self, conn, device_id);
    }

    pub fn pushPolicy(self: *Node, conn: network.Connection) !usize {
        return gossip.pushPolicy(self, conn);
    }

    pub fn pushAdmissions(self: *Node, conn: network.Connection) !usize {
        return gossip.pushAdmissions(self, conn);
    }

    pub fn dialThroughRelay(self: *Node, target: id.NodeID) !network.Connection {
        return relay_service.dialThroughRelay(self, target);
    }

    pub fn enableRelay(self: *Node) void {
        return relay_service.enableRelay(self);
    }

    pub fn setSwarmEpoch(self: *Node, epoch: u64) void {
        return gossip.setSwarmEpoch(self, epoch);
    }

    pub fn sweepAdmissions(self: *Node, sample: usize) !usize {
        return gossip.sweepAdmissions(self, sample);
    }

    pub fn pushRevocations(self: *Node, conn: network.Connection) !usize {
        return gossip.pushRevocations(self, conn);
    }

    pub fn sendRotation(self: *Node, conn: network.Connection, new_key: [32]u8, epoch: u64) !bool {
        return gossip.sendRotation(self, conn, new_key, epoch);
    }

    pub fn serve(self: *Node, conn: network.Connection) !void {
        _ = conn.getRemoteNodeID();

        while (true) {
            const stream = conn.acceptStream() catch |err| {
                // If the connection is closed, stop serving
                if (err == error.SessionClosed or err == error.EndOfStream or err == error.ConnectionResetByPeer) break;
                std.debug.print("Failed to accept stream: {any}\n", .{err});
                break;
            };

            // Handle stream in a new thread. The thread holds its own
            // connection reference so the stream outlives connection reaping.
            const handler = struct {
                fn run(n: *Node, s: network.Stream, c: network.Connection) void {
                    defer n.finishHandler();
                    defer c.deinit();
                    s.setTimeout(n.rpc_timeout_ms);
                    // A relay request takes the stream over.
                    const taken = n.handleRequest(s, c) catch |h_err| blk: {
                        std.debug.print("Error handling DHT request: {any}\n", .{h_err});
                        break :blk false;
                    };
                    if (!taken) s.close();
                }
            };
            if (!self.startHandler()) {
                stream.close();
                continue;
            }
            conn.retain();
            const thread = std.Thread.spawn(.{}, handler.run, .{ self, stream, conn }) catch |err| {
                std.debug.print("Failed to spawn DHT request handler: {any}\n", .{err});
                self.finishHandler();
                conn.deinit();
                stream.close();
                continue;
            };
            thread.detach();
        }
        std.debug.print("DHT Serve loop exiting. (Public: {any})\n", .{self.is_public.load(.acquire)});
    }

    /// Answers one request. Returns whether the stream was taken over (a
    /// relay request); otherwise the caller closes it.
    fn handleRequest(self: *Node, stream: network.Stream, conn: network.Connection) !bool {
        const msg = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer msg.deinit(self.allocator);

        // NOTE: We do NOT add the peer here anymore. We wait for PING to get the correct port.

        switch (msg.payload) {
            .PING => |p| try self.handlePing(stream, conn, msg.sender_id, p.port, p.roles, p.swarm, p.announced.slice()),
            .FIND_NODE => |p| try self.respondCloserPeers(stream, p.target, .find_node),
            .FIND_VALUE => |p| try self.handleFindValue(stream, p.key),
            .STORE => |p| try self.handleStore(stream, p.key, p.value),
            .GET_BLOCK => |p| try self.handleGetBlock(stream, conn, p.cid),
            .GET_SHARES => try self.handleGetShares(stream),
            .GET_SWARM => |p| try self.handleGetSwarm(stream, conn.getRemoteNodeID(), p.have),
            .GET_NODE_INFO => try self.handleGetNodeInfo(stream, conn),
            .GET_DERIVED => |p| try self.handleGetDerived(stream, conn, p.cid, p.kind),
            .ROTATE_KEY => |p| try gossip.handleRotateKey(self, stream, conn, p.epoch, p.new_key, p.signer_key, p.signature),
            .REVOKE => |p| try gossip.handleRevoke(self, stream, p.device_id, p.signer_key, p.at, p.signature),
            .ADMIT => |p| try gossip.handleAdmit(self, stream, p),
            .POLICY => |p| try gossip.handlePolicy(self, stream, p.record),
            .ADD_PROVIDER => |p| try self.handleAddProvider(stream, conn, p.key),
            .GET_PROVIDERS => |p| try self.handleGetProviders(stream, p.key),
            .DIAL_BACK => |p| try self.handleDialBack(conn, p.port),
            .RELAY_CONNECT => |p| {
                relay_service.handleRelayConnect(self, stream, conn, p.target);
                return true;
            },
            .RELAY_INCOMING => |p| return relay_service.handleRelayIncoming(self, stream, conn, p.from),
            else => {
                std.debug.print("Received unhandled DHT message type: {any}\n", .{msg.payload});
            },
        }
        return false;
    }

    fn handlePing(self: *Node, stream: network.Stream, conn: network.Connection, claimed_id: id.NodeID, port: u16, roles: u8, swarm: [32]u8, announced_addrs: []const network.Address) !void {
        // The handshake authenticated the connection; a PING may not claim
        // another node's identity (or ours) to plant it in the routing table.
        const sender_id = conn.getRemoteNodeID();
        if (!claimed_id.eql(sender_id)) return error.PeerIdMismatch;
        self.recordPeerRoles(sender_id, roles, swarm);

        // If we receive an INCOMING ping, it means we are reachable!
        self.is_public.store(true, .release);

        // Construct correct address from socket IP + Payload Port
        var address = conn.getPeerAddress();
        const relayed = address.isUnspecified();
        std.debug.print("Received PING from {x}. Address from sock: {f}, Port from payload: {d}\n", .{ sender_id.bytes[0..4], address, port });
        if (port != 0) address.setPort(port);

        // Add to routing table with CORRECT port
        var info = kbucket.PeerInfo{
            .id = sender_id,
            .last_seen = sync.timestamp(),
        };
        // Through a relay the socket says nothing about the sender.
        if (!relayed and local_addrs.classify(address) != .invalid) _ = info.addAddressFrom(address, .observed, info.last_seen);
        // And every other way it says it can be reached (Tailscale, ...).
        for (announced_addrs) |addr| {
            if (acceptAnnounced(addr, conn.getPeerAddress())) _ = info.addAddressFrom(addr, .announced, info.last_seen);
        }
        self.addVerifiedPeer(info);
        std.debug.print("Added peer {f} ({d} addresses) to routing table.\n", .{ address, info.addrs_count });

        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .PONG = .{ .port = self.manager.bound_port, .announced = self.announced(), .roles = self.announcedRoles(), .swarm = self.announcedSwarm() } },
        };
        try response.send(self.allocator, stream);
    }

    /// Replies with the K closest known peers to `target`.
    fn respondCloserPeers(self: *Node, stream: network.Stream, target: id.NodeID, kind: enum { find_node, find_value }) !void {
        const closer = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk try self.routing_table.getClosestPeers(target, kbucket.K);
        };
        defer self.allocator.free(closer);

        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = switch (kind) {
                .find_node => .{ .FIND_NODE_RESPONSE = .{ .closer_peers = closer } },
                .find_value => .{ .FIND_VALUE_RESPONSE = .{ .closer_peers = closer } },
            },
        };
        try response.send(self.allocator, stream);
    }

    fn handleStore(self: *Node, stream: network.Stream, key: id.NodeID, value: []const u8) !void {
        var stored = true;
        self.localStore(key, value) catch |err| {
            std.debug.print("STORE rejected: {any}\n", .{err});
            stored = false;
        };
        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .STORE_ACK = .{ .stored = stored } },
        };
        try response.send(self.allocator, stream);
    }

    fn handleAddProvider(self: *Node, stream: network.Stream, conn: network.Connection, key: id.NodeID) !void {
        const provider = conn.getRemoteNodeID();
        var stored = true;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.providers.add(self.allocator, key, provider, sync.timestamp()) catch |err| {
                std.debug.print("ADD_PROVIDER rejected: {any}\n", .{err});
                stored = false;
            };
        }
        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .STORE_ACK = .{ .stored = stored } },
        };
        try response.send(self.allocator, stream);
    }

    fn handleGetProviders(self: *Node, stream: network.Stream, key: id.NodeID) !void {
        var buf: [providers_mod.max_per_key]id.NodeID = undefined;
        const list = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk self.providers.get(key, sync.timestamp(), &buf);
        };
        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .PROVIDERS = .{ .providers = list } },
        };
        try response.send(self.allocator, stream);
    }

    fn handleGetBlock(self: *Node, stream: network.Stream, conn: network.Connection, cid: [32]u8) !void {
        var data: ?[]const u8 = null;
        defer if (data) |d| self.allocator.free(d);
        if (self.block_store) |block_store| {
            if (try block_store.get(&cid, self.allocator)) |block| data = block.data;
        }
        // Logged on a swarm backup only: it is meant to hold every block, so
        // a miss there is news. Other devices are asked for blocks they
        // don't have all the time.
        if (data == null and self.announcedRoles() & rpc.Roles.swarm_backup != 0) {
            const requester = conn.getRemoteNodeID();
            std.debug.print("GET_BLOCK miss {x} requester={x}\n", .{ cid[0..4], requester.bytes[0..4] });
        }
        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .BLOCK = .{ .data = data } },
        };
        try response.send(self.allocator, stream);
    }

    fn trustsDevice(self: *Node, authenticated_device: ?id.NodeID) bool {
        const trust = self.trust_store orelse return false;
        const device = authenticated_device orelse return false;
        return trust.isTrusted(.{ .bytes = device.bytes });
    }

    /// GET_NODE_INFO: only devices this one trusts learn about it; others
    /// get an empty reply.
    fn handleGetNodeInfo(self: *Node, stream: network.Stream, conn: network.Connection) !void {
        const trusted = self.trustsDevice(conn.getRemoteDeviceID());
        const info: []u8 = if (trusted) (if (self.info_source) |source| source.infoFn(source.ctx, self.allocator) catch |err| blk: {
            std.debug.print("NODE_INFO: unavailable: {any}\n", .{err});
            break :blk &.{};
        } else &.{}) else &.{};
        defer self.allocator.free(info);
        const response = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .NODE_INFO = .{ .info = info } } };
        try response.send(self.allocator, stream);
    }

    /// Asks `conn`'s device about itself; caller-owned encoded info
    /// (node_info.decode). error.NotTrusted when it doesn't trust this one.
    pub fn fetchNodeInfo(self: *Node, conn: network.Connection, allocator: std.mem.Allocator) ![]u8 {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);
        const msg = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .GET_NODE_INFO = {} } };
        try msg.send(self.allocator, stream);
        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);
        switch (response.payload) {
            .NODE_INFO => |p| {
                if (p.info.len == 0) return error.NotTrusted;
                return allocator.dupe(u8, p.info);
            },
            else => return error.InvalidResponse,
        }
    }

    /// GET_DERIVED: what the source says. Any peer of the swarm may ask;
    /// the source is told whether it is a trusted device, and does no work
    /// for one that is not.
    fn handleGetDerived(self: *Node, stream: network.Stream, conn: network.Connection, cid: [32]u8, kind: u8) !void {
        const answer: DerivedAnswer = if (self.derived_source) |source|
            source.answerFn(source.ctx, self.allocator, self.trustsDevice(conn.getRemoteDeviceID()), cid, kind) catch |err| blk: {
                std.debug.print("DERIVED: unavailable: {any}\n", .{err});
                break :blk .{ .none = derived_failed };
            }
        else
            .not_held;
        defer if (answer == .found) self.allocator.free(answer.found);
        const payload: @FieldType(rpc.MessagePayload, "DERIVED") = switch (answer) {
            // A source's answer outside the message's bounds is its
            // failure, not a reason to drop the stream.
            .found => |data| if (data.len == 0 or data.len > rpc.max_derived_len) .{ .status = .none, .reason = derived_failed } else .{ .status = .found, .data = data },
            .not_held => .{ .status = .not_held },
            .none => |reason| .{ .status = .none, .reason = reason },
            .busy => .{ .status = .busy },
            .unknown_kind => .{ .status = .unknown_kind },
        };
        const response = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .DERIVED = payload } };
        try response.send(self.allocator, stream);
    }

    /// Asks `conn`'s device for what it derives from the file `cid` for
    /// `kind` (GET_DERIVED). The bytes of `.found` are caller-owned
    /// (allocated with `allocator`) and unchecked. A device from before
    /// this message closes the stream: error.EndOfStream.
    pub fn fetchDerived(self: *Node, conn: network.Connection, cid: [32]u8, kind: u8, allocator: std.mem.Allocator) !DerivedReply {
        const stream = try conn.openStream();
        defer stream.close();
        stream.setTimeout(self.rpc_timeout_ms);
        const msg = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .GET_DERIVED = .{ .cid = cid, .kind = kind } } };
        try msg.send(self.allocator, stream);
        const response = try rpc.Message.deserialize(self.allocator, stream.reader());
        defer response.deinit(self.allocator);
        switch (response.payload) {
            .DERIVED => |p| return switch (p.status) {
                .found => .{ .found = try allocator.dupe(u8, p.data) },
                .not_held => .not_held,
                .none => .{ .none = p.reason },
                .busy => .busy,
                .unknown_kind => .unknown_kind,
            },
            else => return error.InvalidResponse,
        }
    }

    fn handleGetShares(self: *Node, stream: network.Stream) !void {
        const empty_listing = [_]u8{ 2, 0, 0 }; // dir block, zero entries
        const listing: []u8 = if (self.share_source) |source|
            try source.listFn(source.ctx, self.allocator)
        else
            try self.allocator.dupe(u8, &empty_listing);
        defer self.allocator.free(listing);
        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .SHARES = .{ .nickname = self.nickname, .listing = listing } },
        };
        try response.send(self.allocator, stream);
    }

    fn handleGetSwarm(self: *Node, stream: network.Stream, peer: id.NodeID, have: [32]u8) !void {
        const same = if (self.swarm_source) |source| (if (source.digestFn) |f| std.mem.eql(u8, &f(source.ctx), &have) else false) else false;
        const manifest: []u8 = if (same)
            try self.allocator.alloc(u8, 0)
        else if (self.swarm_source) |source|
            try source.listFn(source.ctx, self.allocator)
        else
            try self.allocator.dupe(u8, "[]");
        defer self.allocator.free(manifest);
        const response = rpc.Message{ .sender_id = self.manager.node_id, .payload = .{ .SWARM = .{ .manifest = manifest } } };
        try response.send(self.allocator, stream);
        // Who asks says what it has: heard now, not with its next ping,
        // which may be minutes away.
        self.notePeerSwarm(peer, have);
        if (!same) if (self.swarm_source) |source| if (source.newsFn) |f| f(source.ctx);
    }

    /// `peer` was seen to have the swarm manifest `digest`.
    pub fn notePeerSwarm(self: *Node, peer: id.NodeID, digest: [32]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.peer_roles.entries[0..self.peer_roles.count]) |*e| {
            if (e.id.eql(peer)) e.swarm = digest;
        }
    }

    fn handleFindValue(self: *Node, stream: network.Stream, key: id.NodeID) !void {
        // Copy under the lock: the stored slice may be replaced concurrently.
        const val_opt: ?[]u8 = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const val = self.storage.get(key) orelse break :blk null;
            break :blk try self.allocator.dupe(u8, val);
        };

        const val = val_opt orelse return self.respondCloserPeers(stream, key, .find_value);
        defer self.allocator.free(val);

        const response = rpc.Message{
            .sender_id = self.manager.node_id,
            .payload = .{ .FIND_VALUE_RESPONSE = .{ .value = val } },
        };
        try response.send(self.allocator, stream);
    }

    fn handleDialBack(self: *Node, conn: network.Connection, port: u16) !void {
        // Dial back the authenticated peer, never an ID taken from the payload.
        const sender_id = conn.getRemoteNodeID();
        var address = conn.getPeerAddress();
        if (address.isUnspecified()) return; // relayed: nothing to dial
        address.setPort(port);
        std.debug.print("AutoNAT: Attempting dial-back to {f}\n", .{address});

        // Attempt to dial back. If it succeeds, the other peer knows they are public.
        const dial_back_conn = self.manager.connectToPeer(address, self.swarm_key, sender_id) catch |err| {
            std.debug.print("AutoNAT: Dial-back to {f} failed: {any}\n", .{ address, err });
            return;
        };
        defer dial_back_conn.deinit();

        std.debug.print("AutoNAT: Dial-back to {f} successful!\n", .{address});
        // Send PING over the NEW connection to confirm
        try self.ping(dial_back_conn);
    }
};

test "localStore enforces value, byte and key limits" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    node.store_limits = .{ .max_value_len = 8, .max_total_bytes = 12, .max_keys = 2 };

    const k1 = id.NodeID{ .bytes = [_]u8{1} ** 32 };
    const k2 = id.NodeID{ .bytes = [_]u8{2} ** 32 };
    const k3 = id.NodeID{ .bytes = [_]u8{3} ** 32 };

    try std.testing.expectError(error.ValueTooLarge, node.localStore(k1, "123456789"));
    try node.localStore(k1, "12345678");
    try std.testing.expectError(error.StorageFull, node.localStore(k2, "12345"));
    try node.localStore(k2, "1234");
    // Replacing a value counts only the difference.
    try node.localStore(k1, "1234");
    try std.testing.expectEqual(@as(usize, 8), node.stored_bytes);
    try std.testing.expectError(error.StorageFull, node.localStore(k3, "1"));
}

test "handler admission is capped and drain permanently stops admission" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    for (0..Node.max_handlers) |_| try std.testing.expect(node.startHandler());
    try std.testing.expect(!node.startHandler());
    node.finishHandler();
    try std.testing.expect(node.startHandler());
    for (0..Node.max_handlers) |_| node.finishHandler();
    node.drainHandlers();
    node.drainHandlers();
    try std.testing.expect(!node.startHandler());
}

test "recent peer maps prune expired deadlines" {
    var map: std.AutoHashMapUnmanaged(id.NodeID, i64) = .empty;
    defer map.deinit(std.testing.allocator);
    const old = id.NodeID{ .bytes = [_]u8{1} ** 32 };
    const live = id.NodeID{ .bytes = [_]u8{2} ** 32 };
    try map.put(std.testing.allocator, old, 30);
    try map.put(std.testing.allocator, live, 31);
    pruneRecent(&map, 30);
    try std.testing.expect(!map.contains(old));
    try std.testing.expect(map.contains(live));
}

test "drain waits for an admitted handler and refuses concurrent admission" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    try std.testing.expect(node.startHandler());
    var finished: std.atomic.Value(bool) = .init(false);
    const Waiter = struct {
        fn run(n: *Node, done: *std.atomic.Value(bool)) void {
            n.drainHandlers();
            done.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ &node, &finished });
    while (!node.stopping.load(.acquire)) sync.sleep(std.time.ns_per_ms);
    const stopped_admission = !node.startHandler();
    const waited = !finished.load(.acquire);
    node.finishHandler();
    thread.join();
    try std.testing.expect(stopped_admission);
    try std.testing.expect(waited);
    try std.testing.expect(finished.load(.acquire));
}

test "concurrent rotations apply an epoch once and reject the maximum epoch" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const path = try std.fs.path.join(allocator, &.{ base, "trust" });
    defer allocator.free(path);
    const identity = try identity_mod.Identity.fromSeed([_]u8{3} ** 32);
    const peer = try identity_mod.Identity.fromSeed([_]u8{4} ** 32);
    var trust = try device_trust.Store.load(allocator, path, identity.seed());
    defer trust.deinit();
    _ = try trust.upsert(peer.publicKey(), [_]u8{9} ** 32, "peer", 1);
    node.trust_store = &trust;
    const Sink = struct {
        count: usize = 0,
        fn apply(ctx: *anyopaque, _: [32]u8, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
        fn run(n: *Node, signer: identity_mod.Identity, sig: [64]u8) void {
            _ = gossip.applyRotation(n, signer.deviceId(), 5, [_]u8{7} ** 32, signer.publicKey(), sig);
        }
    };
    var sink = Sink{};
    node.rotation_sink = .{ .ctx = &sink, .applyFn = Sink.apply };
    const key = [_]u8{7} ** 32;
    const signature = try peer.sign(&device_rotation.message(5, key));
    const t1 = try std.Thread.spawn(.{}, Sink.run, .{ &node, peer, signature });
    const t2 = std.Thread.spawn(.{}, Sink.run, .{ &node, peer, signature }) catch |err| {
        t1.join();
        return err;
    };
    t1.join();
    t2.join();
    const count = sink.count;
    try std.testing.expectEqual(@as(usize, 1), count);
    const max_sig = try peer.sign(&device_rotation.message(std.math.maxInt(u64), key));
    try std.testing.expect(!gossip.applyRotation(&node, peer.deviceId(), std.math.maxInt(u64), key, peer.publicKey(), max_sig));
}

/// Only a socket equal to a dial candidate proves that candidate was used.
fn matchingAddress(sock: network.Address, candidates: []const network.Address) ?network.Address {
    if (local_addrs.classify(sock) == .invalid) return null;
    for (candidates) |addr| if (addr.eql(sock)) return sock;
    return null;
}

fn acceptAnnounced(addr: network.Address, sock: network.Address) bool {
    const scope = local_addrs.classify(addr);
    const socket_scope = local_addrs.classify(sock);
    return acceptAnnouncedScope(scope, socket_scope, if (scope == .private) local_addrs.onLink(addr) else false, if (scope == .cgnat) local_addrs.haveCgnat() else false);
}

fn acceptAnnouncedScope(scope: local_addrs.Scope, socket: local_addrs.Scope, on_link: bool, have_cgnat: bool) bool {
    return switch (scope) {
        .invalid => false,
        .loopback => socket == .loopback,
        .private => socket == .loopback or socket == .private or socket == .cgnat or on_link,
        .cgnat => socket == .cgnat or have_cgnat,
        .public => true,
    };
}

test "announced scopes respect the authenticated socket and local networks" {
    try std.testing.expect(!acceptAnnouncedScope(.private, .public, false, false));
    try std.testing.expect(acceptAnnouncedScope(.private, .public, true, false));
    try std.testing.expect(acceptAnnouncedScope(.private, .private, false, false));
    try std.testing.expect(acceptAnnouncedScope(.loopback, .loopback, false, false));
    try std.testing.expect(!acceptAnnouncedScope(.loopback, .public, false, false));
    try std.testing.expect(!acceptAnnouncedScope(.cgnat, .public, false, false));
    try std.testing.expect(acceptAnnouncedScope(.cgnat, .public, false, true));
    try std.testing.expect(!acceptAnnouncedScope(.invalid, .loopback, true, true));
}

test "lookup candidate socket matching rejects inbound pooled and relay addresses" {
    const addr = network.Address.initIp4(.{ 127, 0, 0, 1 }, 13500);
    try std.testing.expect(matchingAddress(addr, &.{addr}) != null);
    try std.testing.expect(matchingAddress(network.Address.initIp4(.{ 127, 0, 0, 1 }, 55555), &.{addr}) == null);
    try std.testing.expect(matchingAddress(network.Address.initIp4(.{ 0, 0, 0, 0 }, 0), &.{addr}) == null);
}

test "lookup prioritizes known addresses and confines hearsay-only failure" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    var peer = kbucket.PeerInfo{ .id = .{ .bytes = [_]u8{9} ** 32 }, .last_seen = 1 };
    const real = network.Address.initIp4(.{ 127, 0, 0, 1 }, 13505);
    _ = peer.addAddress(real);
    _ = try node.routing_table.addPeer(peer);
    var hearsay = kbucket.PeerInfo{ .id = peer.id, .last_seen = 2 };
    _ = hearsay.addAddressFrom(network.Address.initIp4(.{ 192, 0, 2, 1 }, 9), .hearsay, 2);
    const candidate = node.lookupCandidate(hearsay);
    try std.testing.expect(candidate.tried_known);
    try std.testing.expect(candidate.peer.addresses[0].eql(real));
    hearsay.id = .{ .bytes = [_]u8{10} ** 32 };
    const hearsay_only = node.lookupCandidate(hearsay);
    try std.testing.expect(!hearsay_only.tried_known);
    try std.testing.expectEqual(@as(u8, 1), hearsay_only.peer.addrs_count);
    var state = try lookup_mod.LookupState.init(allocator, hearsay.id, &.{hearsay});
    defer state.deinit();
    node.rpc_timeout_ms = 20;
    // Empty addresses fail immediately; the actual worker must preserve known peers.
    hearsay.addrs_count = 0;
    Node.lookupNodeWorker(&node, &state, hearsay, hearsay.id);
    try std.testing.expect(node.routing_table.contains(peer.id));
}

test "announced role copies include disconnected peers and obey the output bound" {
    var manager = network.manager.ConnectionManager.initExplicit(std.testing.allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(std.testing.allocator, &manager, "k" ** 32);
    defer node.deinit();
    const backup = id.NodeID{ .bytes = [_]u8{7} ** 32 };
    node.recordPeerRoles(backup, rpc.Roles.swarm_backup, rpc.no_swarm);
    node.recordPeerRoles(.{ .bytes = [_]u8{8} ** 32 }, 0, rpc.no_swarm);
    node.recordPeerRoles(.{ .bytes = [_]u8{9} ** 32 }, rpc.Roles.swarm_backup, rpc.no_swarm);
    var out: [1]id.NodeID = undefined;
    try std.testing.expectEqual(@as(usize, 1), node.copyPeersWithRole(rpc.Roles.swarm_backup, &out));
    try std.testing.expectEqual(backup, out[0]);
    try std.testing.expectEqual(@as(usize, 0), node.copyPeersWithRole(rpc.Roles.swarm_backup, out[0..0]));
}

test "announced roles not heard lately are not copied" {
    var manager = network.manager.ConnectionManager.initExplicit(std.testing.allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(std.testing.allocator, &manager, "k" ** 32);
    defer node.deinit();
    const old = id.NodeID{ .bytes = [_]u8{7} ** 32 };
    const fresh = id.NodeID{ .bytes = [_]u8{9} ** 32 };
    const now = sync.monotonicMillis();
    // A backup that re-joined: its old ID was last heard long ago.
    node.mutex.lock();
    node.recordPeerRolesLocked(old, rpc.Roles.swarm_backup, rpc.no_swarm, now - Node.role_fresh_ms - 1);
    node.mutex.unlock();
    node.recordPeerRoles(fresh, rpc.Roles.swarm_backup, rpc.no_swarm);
    var out: [4]id.NodeID = undefined;
    try std.testing.expectEqualSlices(id.NodeID, &.{fresh}, out[0..node.copyPeersWithRole(rpc.Roles.swarm_backup, &out)]);
}

test "node info trust uses the authenticated device identity" {
    const allocator = std.testing.allocator;
    var manager = network.manager.ConnectionManager.initExplicit(allocator, .tcp, network.noise.KeyPair.generate());
    defer manager.deinit();
    var node = Node.init(allocator, &manager, "k" ** 32);
    defer node.deinit();
    var trust = try @import("../../device/trust.zig").Store.load(allocator, "test_node_info_identity.store", null);
    defer trust.deinit();
    const identity = try @import("../../device/identity.zig").Identity.fromSeed([_]u8{0x63} ** 32);
    _ = try trust.upsert(identity.publicKey(), manager.identity_key.public_key, "Member", 1);
    node.trust_store = &trust;
    try std.testing.expect(node.trustsDevice(identity.deviceId()));
    try std.testing.expect(!node.trustsDevice(null));
    const stranger = try @import("../../device/identity.zig").Identity.fromSeed([_]u8{0x70} ** 32);
    try std.testing.expect(!node.trustsDevice(stranger.deviceId()));
    try std.testing.expect(trust.revoke(id.DeviceID.fromPublicKey(identity.publicKey())));
    try std.testing.expect(!node.trustsDevice(identity.deviceId()));
}
