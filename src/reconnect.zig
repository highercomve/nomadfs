//! Finding the swarm's devices and staying in touch with them: the
//! configured bootstrap peers, the devices met before (net/discovery/
//! known_peers.zig), the periodic lookup of new ones, and what each known
//! device's state is right now, for front ends.
//!
//! One thread (start) does it round by round and owns everything here that
//! has no lock of its own. A round dials many devices at once
//! (sync.parallelFor) and joins them all.

const std = @import("std");
const net = @import("net/mod.zig");
const device = @import("device/mod.zig");
const cluster = @import("cluster/mod.zig");
const sync = @import("sync.zig");
const nowSeconds = @import("node_info.zig").nowSeconds;
const KnownPeers = net.discovery.known_peers.KnownPeers;

pub const Reconnect = struct {
    allocator: std.mem.Allocator,
    connection_manager: *net.transport.manager.ConnectionManager,
    discovery_node: *net.discovery.Node,
    block_manager: *cluster.BlockManager,
    trust_store: *device.trust.Store,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    /// Ends the thread's sleep: stopping, a connection lost, another
    /// network, `greet`.
    alarm: sync.Alarm = .{},
    /// A round is wanted now: this device began or ended its rest, and the
    /// others hear of it with the round's pings.
    greet: std.atomic.Value(bool) = .init(false),
    status_mutex: sync.Mutex = .{},
    status_now: Status = .{},
    /// What the thread knows of the devices met before, for `knownDevices`.
    /// Guarded by `known_mutex`.
    known_mutex: sync.Mutex = .{},
    known: [KnownPeers.max_entries]Known = undefined,
    known_count: usize = 0,
    // The rest is the thread's alone.
    /// The round under way was asked for, or follows a change of network:
    /// phones at rest are pinged too.
    greeting: bool = true,
    /// Devices met before, with all their addresses; re-dialed to rejoin
    /// the swarm from any network (Tailscale away from home).
    known_peers: KnownPeers,
    /// When to try an unreachable known device again (ms), and how many
    /// tries failed in a row.
    redial: std.AutoHashMapUnmanaged(net.id.NodeID, Redial) = .empty,
    /// When this device lost its last anchor (monotonic ms), or null while
    /// one answers.
    cut_off_since_ms: ?i64 = null,
    /// connection_manager.network_changes as last acted on.
    network_changes: u32 = 0,
    /// connection_manager.lost as of the last round that answered it.
    lost_seen: u32 = 0,
    /// When `known_peers` was last written (monotonic ms).
    saved_at_ms: i64 = 0,

    const save_seen_ms: i64 = 10 * std.time.ms_per_min;

    /// `peers_path`: where the devices met are remembered.
    pub fn create(
        allocator: std.mem.Allocator,
        connection_manager: *net.transport.manager.ConnectionManager,
        discovery_node: *net.discovery.Node,
        block_manager: *cluster.BlockManager,
        trust_store: *device.trust.Store,
        peers_path: []const u8,
    ) !*Reconnect {
        const self = try allocator.create(Reconnect);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .connection_manager = connection_manager,
            .discovery_node = discovery_node,
            .block_manager = block_manager,
            .trust_store = trust_store,
            .known_peers = try KnownPeers.load(allocator, std.Io.Threaded.global_single_threaded.io(), peers_path),
            .saved_at_ms = sync.monotonicMillis(),
        };
        connection_manager.on_news = &self.alarm;
        return self;
    }

    /// After the connection manager stopped: its reaper rings `alarm`.
    pub fn destroy(self: *Reconnect) void {
        self.stop();
        self.connection_manager.on_news = null;
        self.known_peers.deinit();
        self.redial.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// (Re)starts the thread. Both slices must outlive it.
    pub fn start(self: *Reconnect, peer_urls: [][]const u8, swarm_key: []const u8) !void {
        self.stop();
        self.running.store(true, .release);
        self.connection_manager.settle();
        self.thread = try std.Thread.spawn(.{}, run, .{ self, peer_urls, swarm_key });
    }

    /// Tells the thread to end, without waiting for it.
    pub fn cancel(self: *Reconnect) void {
        self.running.store(false, .release);
        self.alarm.ring();
    }

    pub fn stop(self: *Reconnect) void {
        self.cancel();
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    /// Starts a round now that tells every device this one's roles.
    pub fn greetAll(self: *Reconnect) void {
        self.greet.store(true, .release);
        self.alarm.ring();
    }

    fn isRunning(self: *const Reconnect) bool {
        return self.running.load(.acquire);
    }

    fn run(self: *Reconnect, peer_urls: [][]const u8, swarm_key: []const u8) void {
        defer self.setPhase(.waiting);
        self.publishKnown(true);
        self.setPhase(.bootstrapping);
        var bootstraps = BootstrapPeers{ .owner = self, .swarm_key = swarm_key };
        defer bootstraps.pending.deinit(self.allocator);
        for (peer_urls) |url| bootstraps.pending.append(self.allocator, .{ .url = url }) catch break;

        self.dialEveryone(&bootstraps, swarm_key);
        std.debug.print("Bootstrap connections complete. Starting periodic peer discovery and maintenance...\n", .{});
        if (self.isRunning()) {
            std.debug.print("Starting initial self-lookup...\n", .{});
            self.discoverPeers();
            std.debug.print("Initial self-lookup complete. Routing table dump:\n", .{});
            {
                // Request handlers change the table under this mutex.
                self.discovery_node.mutex.lock();
                defer self.discovery_node.mutex.unlock();
                self.discovery_node.routing_table.dump();
            }
            self.setPhase(.maintaining);
            self.rememberPeers();
        }
        // Alone: nothing to do but try the bootstrap peers again.
        if (self.connection_manager.getConnectionsCount() == 0 and bootstraps.retry() and self.isRunning()) {
            // Devices that failed before may be reached through this one.
            self.forgetDialFailures();
            self.maintenanceRound(0, null, swarm_key);
        }
        self.setPhase(.waiting);

        // Keep finding devices. A personal swarm is a handful of devices
        // that come and go (a phone joins after this one started, a laptop
        // wakes up), and the one-time lookup above only saw who was there
        // then: look again every 30 s, which costs a few small requests.
        // Then the standard refresh of buckets nobody touched for an hour.
        var round: u32 = 0;
        var pause_ns: u64 = round_ns;
        while (true) : (round +%= 1) {
            const woken = self.sleepUntilNextRound(pause_ns);
            if (woken == .stopped) return;
            self.greeting = woken != .due;
            // Bootstrap peers still missing: at first, then now and then,
            // and always from a new network.
            const missing = bootstraps.left() > 0 and (woken == .new_network or round < 4 or round % 10 == 0);
            self.maintenanceRound(round, if (missing) &bootstraps else null, swarm_key);
            self.setPhase(.waiting);
            // Cut off from every anchor (the relay, the bootstrap peers):
            // look again every few seconds, not every 30.
            pause_ns = self.nextRoundNs();
        }
    }

    /// Dials the bootstrap peers not reached yet on the side, once each, and
    /// the known devices meanwhile: one that is gone must not hold them up.
    fn dialEveryone(self: *Reconnect, bootstraps: *BootstrapPeers, swarm_key: []const u8) void {
        var reached_before: usize = 0;
        bootstraps.dialed.store(false, .release);
        if (std.Thread.spawn(.{}, BootstrapPeers.dialOnTheSide, .{bootstraps})) |thread| {
            defer thread.join();
            // One that is up answers within this, and is then the relay for
            // the rest and not dialed a second time as a known device.
            bootstraps.waitForDial(bootstrap_head_start_ms);
            reached_before = bootstraps.reached.load(.acquire);
            self.setPhase(.reconnecting);
            self.dialKnownPeers(swarm_key);
        } else |_| {
            _ = bootstraps.dial();
            reached_before = bootstraps.reached.load(.acquire);
            self.setPhase(.reconnecting);
            self.dialKnownPeers(swarm_key);
        }
        if (bootstraps.reached.load(.acquire) == reached_before or !self.isRunning()) return;
        // One answered after devices may have been given up on for want of
        // a relay.
        self.forgetDialFailures();
        self.dialKnownPeers(swarm_key);
    }

    /// One pass of the bootstrap loop: reconnect, look up, remember, and on
    /// every other round the slower table and membership upkeep.
    fn maintenanceRound(self: *Reconnect, round: u32, bootstraps: ?*BootstrapPeers, swarm_key: []const u8) void {
        const discovery_node = self.discovery_node;
        // What PINGs say about this device: the network may have
        // changed under us (Wi-Fi to mobile data and back).
        discovery_node.setRole(net.discovery.rpc.Roles.metered, !net.local_addrs.onUnmeteredNetwork());
        // Devices the command line added while this node runs (--invite,
        // --trust, --revoke): merged in, and vouched for to the swarm by
        // the membership push like any other member.
        if (self.trust_store.syncFromDisk() catch false) std.debug.print("trust: picked up changes to {s}\n", .{self.trust_store.path});
        // Back in touch with devices we lost (we changed networks, they
        // woke up), then ask around for new ones, then remember them all.
        self.setPhase(.reconnecting);
        if (bootstraps) |peers| self.dialEveryone(peers, swarm_key) else self.dialKnownPeers(swarm_key);
        if (!self.isRunning()) return;
        self.discoverPeers();
        self.setPhase(.maintaining);
        self.rememberPeers();
        if (round % 2 != 1) return;
        discovery_node.refreshBuckets() catch |err| {
            std.debug.print("Bucket refresh error: {any}\n", .{err});
        };
        // Revocation anti-entropy: the push-on-connect path misses peers
        // that never dial us until they do.
        _ = discovery_node.sweepRevocations(4) catch |err| {
            std.debug.print("Revocation sweep error: {any}\n", .{err});
        };
        _ = discovery_node.sweepAdmissions(4) catch |err| {
            std.debug.print("Membership sweep error: {any}\n", .{err});
        };
    }

    /// What the bootstrap thread is doing: dialing the configured anchors,
    /// redialing known devices, the peer lookup, the upkeep after it
    /// (remembering peers, bucket refresh, membership sweeps), or sleeping.
    pub const Phase = enum { waiting, bootstrapping, reconnecting, looking_up, maintaining };
    pub const Status = struct {
        phase: Phase = .waiting,
        completed_rounds: u32 = 0,
        last_finished_at: u64 = 0,
        last_failed: bool = false,
    };

    pub fn status(self: *Reconnect) Status {
        self.status_mutex.lock();
        defer self.status_mutex.unlock();
        return self.status_now;
    }

    fn setPhase(self: *Reconnect, phase: Phase) void {
        self.status_mutex.lock();
        defer self.status_mutex.unlock();
        self.status_now.phase = phase;
    }

    fn discoverPeers(self: *Reconnect) void {
        self.setPhase(.looking_up);
        var failed = false;
        self.discovery_node.lookup(self.connection_manager.node_id) catch |err| {
            std.debug.print("Peer lookup error: {any}\n", .{err});
            failed = true;
        };
        // The phase stays: the caller moves on to the next step.
        self.status_mutex.lock();
        defer self.status_mutex.unlock();
        self.status_now.completed_rounds +%= 1;
        self.status_now.last_finished_at = nowSeconds();
        self.status_now.last_failed = failed;
    }

    const Redial = struct { at_ms: i64, failures: u8 };
    /// The maintenance round, and the faster one while no anchor answers.
    const round_ns: u64 = 30 * std.time.ns_per_s;
    const resting_round_ns: u64 = 2 * std.time.ns_per_min;
    const cut_off_round_ns: u64 = 5 * std.time.ns_per_s;
    /// While this device is just back (ConnectionManager.settling): what it
    /// didn't reach in one round may answer in the next.
    const settling_round_ns: u64 = 2 * std.time.ns_per_s;
    /// An anchor that doesn't answer is tried again at least this often.
    const anchor_redial_max_ms: i64 = 10 * std.time.ms_per_s;

    /// How long until the next maintenance round. Cut off from every
    /// anchor: fast at first (a network switch, a relay restarting), then
    /// slower, so a relay that is gone for good doesn't keep a phone awake;
    /// with no network at all, nothing is gained by trying sooner.
    fn nextRoundNs(self: *Reconnect) u64 {
        if (self.redial.count() > 0 and self.connection_manager.settling()) return settling_round_ns;
        const steady_ns = if (self.connection_manager.resting.load(.acquire)) resting_round_ns else round_ns;
        if (!self.cutOffFromAnchors()) {
            self.cut_off_since_ms = null;
            return steady_ns;
        }
        var addrs: [4]net.compat.Address = undefined;
        if (net.local_addrs.list(&addrs, 0) == 0) return steady_ns;
        const now = sync.monotonicMillis();
        const since = self.cut_off_since_ms orelse blk: {
            self.cut_off_since_ms = now;
            break :blk now;
        };
        const cut_off_ms = now - since;
        if (cut_off_ms < 2 * std.time.ms_per_min) return cut_off_round_ns;
        if (cut_off_ms < 5 * std.time.ms_per_min) return 15 * std.time.ns_per_s;
        return steady_ns;
    }

    /// Has anchors and no connection to any of them.
    fn cutOffFromAnchors(self: *Reconnect) bool {
        var anchors: [net.discovery.Node.max_anchors]net.id.NodeID = undefined;
        const n = self.discovery_node.copyAnchors(&anchors);
        if (n == 0) return false;
        for (anchors[0..n]) |a| {
            const conn = self.connection_manager.existingConnection(a) orelse continue;
            conn.deinit();
            return false;
        }
        return true;
    }

    /// A remembered device as `knownDevices` tells it. `checking`: a dial is
    /// due or under way.
    const Known = struct { id: net.id.NodeID, last_seen: i64, checking: bool };

    /// Copies the remembered devices to where `knownDevices` reads them. All
    /// count as being checked when `checking`, else as they did before.
    fn publishKnown(self: *Reconnect, checking: bool) void {
        self.known_mutex.lock();
        defer self.known_mutex.unlock();
        var fresh: @TypeOf(self.known) = undefined;
        var n: usize = 0;
        for (self.known_peers.entries.items) |e| {
            if (e.id.eql(self.connection_manager.node_id)) continue;
            const was = for (self.known[0..self.known_count]) |k| {
                if (k.id.eql(e.id)) break k.checking;
            } else false;
            fresh[n] = .{ .id = e.id, .last_seen = e.last_seen, .checking = checking or was };
            n += 1;
        }
        self.known = fresh;
        self.known_count = n;
    }

    fn setChecking(self: *Reconnect, peer: net.id.NodeID, checking: bool) void {
        self.known_mutex.lock();
        defer self.known_mutex.unlock();
        for (self.known[0..self.known_count]) |*k| if (k.id.eql(peer)) {
            k.checking = checking;
        };
    }

    fn clearChecking(self: *Reconnect) void {
        self.known_mutex.lock();
        defer self.known_mutex.unlock();
        for (self.known[0..self.known_count]) |*k| k.checking = false;
    }

    /// A paired device met before, and whether it can be reached now.
    pub const KnownDevice = struct {
        peer: net.id.NodeID,
        /// Its trust store entry: name, fingerprint.
        member: device.trust.Entry,
        state: State,
        /// Unix seconds.
        last_seen: i64,

        pub const State = enum { connected, checking, offline };
    };

    /// The paired devices this one has met, with their state right now.
    /// Asks nothing of the network, so front ends can show it at once and
    /// often. Caller frees the slice.
    pub fn knownDevices(self: *Reconnect, allocator: std.mem.Allocator) ![]KnownDevice {
        var known: @TypeOf(self.known) = undefined;
        const n = blk: {
            self.known_mutex.lock();
            defer self.known_mutex.unlock();
            known = self.known;
            break :blk self.known_count;
        };
        var out: std.ArrayList(KnownDevice) = .empty;
        errdefer out.deinit(allocator);
        for (known[0..n]) |k| {
            // Old identities and strangers have no name to show.
            const member = self.trust_store.memberByNode(k.id) orelse continue;
            const state: KnownDevice.State = if (self.connection_manager.isConnected(k.id)) .connected else if (k.checking) .checking else .offline;
            try out.append(allocator, .{ .peer = k.id, .member = member, .state = state, .last_seen = k.last_seen });
        }
        return out.toOwnedSlice(allocator);
    }

    /// Devices dialed at once.
    const max_parallel_dials = 16;

    /// A device that failed at once waits this long for the round's other
    /// dials, one of which may be the relay that reaches it.
    const relay_grace_ms: i64 = 1500;

    /// One device of a dial round, touched by the one worker that dials it.
    const Dial = struct {
        entry: net.discovery.known_peers.Entry,
        anchor: bool,
        /// Failed before: it coming back is news.
        was_lost: bool,
        outcome: enum { stopped, reached, failed } = .stopped,
    };

    const DialRound = struct {
        owner: *Reconnect,
        dials: []Dial,
        swarm_key: []const u8,
        started_ms: i64,
        /// Dials whose direct part is over.
        tried: std.atomic.Value(usize) = .init(0),
        /// An anchor that was lost answered.
        anchor_back: std.atomic.Value(bool) = .init(false),
        /// This device has something to say to everyone (Reconnect.greeting).
        greeting: bool,

        fn dial(round: *DialRound, i: usize) void {
            const self = round.owner;
            const d = &round.dials[i];
            defer self.setChecking(d.entry.id, false);
            const direct = round.dialDirect(d);
            _ = round.tried.fetchAdd(1, .acq_rel);
            const conn = direct orelse round.dialOtherwise(d) orelse return;
            defer conn.deinit();
            d.outcome = .reached;
            if (d.anchor and d.was_lost) {
                // Back in touch with a relay after losing it: every device
                // that failed meanwhile failed because this one was cut off.
                std.debug.print("bootstrap: anchor {x} back; retrying every device\n", .{d.entry.id.bytes[0..4]});
                self.discovery_node.forgetRelayMisses();
                round.anchor_back.store(true, .release);
            }
            // Refreshes both sides' routing tables and addresses, and keeps
            // a relayed connection from going idle.
            // A phone at rest is spared, unless this device has news.
            if (!round.greeting and self.discovery_node.leaveAlone(d.entry.id)) {
                // A new connection doesn't know yet.
                self.connection_manager.setPeerResting(d.entry.id, true);
                return;
            }
            self.discovery_node.ping(conn) catch {};
        }

        /// The device's own addresses, all at once (connectDirect).
        fn dialDirect(round: *DialRound, d: *Dial) ?net.transport.Connection {
            const self = round.owner;
            const manager = self.connection_manager;
            const peer = d.entry.id;
            if (!self.isRunning()) return null;
            // An anchor (the relay this device goes through) is tried at
            // once, whatever the connection manager's backoff says.
            if (d.anchor) manager.clearBackoff(peer);
            if (manager.dialBackedOff(peer)) return null;
            // Reached only through a relay: a direct connection is tried
            // again, or relays can't reach that device from outside (they
            // don't chain). Failing keeps the relayed one.
            const relayed = manager.onlyRelayed(peer);
            const conn = manager.connectDirect(d.entry.slice(), round.swarm_key, peer) catch return null;
            if (relayed) std.debug.print("bootstrap: {x} reached directly (was relayed)\n", .{peer.bytes[0..4]});
            return conn;
        }

        /// None of its addresses answered: the connection there is by now,
        /// or one through a device that did answer.
        fn dialOtherwise(round: *DialRound, d: *Dial) ?net.transport.Connection {
            const self = round.owner;
            const manager = self.connection_manager;
            while (round.tried.load(.acquire) < round.dials.len and sync.monotonicMillis() - round.started_ms < relay_grace_ms) {
                if (!self.isRunning()) return null;
                sync.sleep(20 * std.time.ns_per_ms);
            }
            if (!self.isRunning()) return null;
            d.outcome = .failed;
            // Failed for another caller moments ago: not tried again yet.
            if (manager.dialBackedOff(d.entry.id)) return null;
            return manager.connectRelayed(d.entry.id) catch null;
        }
    };

    /// Connects to every remembered device, many at once: directly (LAN,
    /// Tailscale, public addresses), or through one of those that answered.
    /// A connected device costs one ping; one that doesn't answer is tried
    /// again later and later (30 s up to 5 min).
    fn dialKnownPeers(self: *Reconnect, swarm_key: []const u8) void {
        const Entry = net.discovery.known_peers.Entry;
        // Whatever ends this, nobody is being checked after it.
        defer self.clearChecking();
        const entries = self.allocator.dupe(Entry, self.known_peers.entries.items) catch return;
        defer self.allocator.free(entries);
        // The relays first, then the devices seen lately: what doesn't fit
        // at once is mostly old identities that will never answer.
        std.mem.sort(Entry, entries, self.discovery_node.anchorSet(), struct {
            fn before(anchors: net.discovery.Node.AnchorSet, a: Entry, b: Entry) bool {
                const first = anchors.has(a.id);
                if (first != anchors.has(b.id)) return first;
                return a.last_seen > b.last_seen;
            }
        }.before);
        self.pruneRedial(entries);
        // An anchor came back: the ones skipped as unreachable are due too.
        if (self.dialRound(entries, swarm_key, false)) _ = self.dialRound(entries, swarm_key, true);
    }

    /// Dials the `entries` that are due (`only_lost`: and not connected).
    /// Returns whether a lost anchor came back, which makes all of them due.
    fn dialRound(self: *Reconnect, entries: []const net.discovery.known_peers.Entry, swarm_key: []const u8, only_lost: bool) bool {
        const now = sync.monotonicMillis();
        var dials: std.ArrayList(Dial) = .empty;
        defer dials.deinit(self.allocator);
        dials.ensureTotalCapacity(self.allocator, entries.len) catch return false;
        for (entries) |e| {
            if (e.id.eql(self.connection_manager.node_id)) continue;
            const waiting = if (self.redial.get(e.id)) |r| r.at_ms > now else false;
            const skip = waiting or (only_lost and self.connection_manager.isConnected(e.id));
            self.setChecking(e.id, !skip);
            if (skip) continue;
            dials.appendAssumeCapacity(.{
                .entry = e,
                .anchor = self.discovery_node.isAnchor(e.id),
                .was_lost = self.redial.contains(e.id),
            });
        }
        var round = DialRound{ .owner = self, .dials = dials.items, .swarm_key = swarm_key, .started_ms = now, .greeting = self.greeting };
        sync.parallelFor(max_parallel_dials, dials.items.len, &round, DialRound.dial);
        if (round.anchor_back.load(.acquire)) {
            self.forgetDialFailures();
            return true;
        }

        for (dials.items) |d| switch (d.outcome) {
            .stopped => {},
            .reached => _ = self.redial.remove(d.entry.id),
            .failed => {
                if (self.connection_manager.settling()) {
                    self.redial.put(self.allocator, d.entry.id, .{ .at_ms = now, .failures = 0 }) catch {};
                    continue;
                }
                const failures = if (self.redial.get(d.entry.id)) |r| r.failures +| 1 else 1;
                const backoff_ms = @min(@as(i64, 30_000) << @intCast(@min(failures - 1, 4)), 5 * 60_000);
                const wait_ms = if (d.anchor) @min(backoff_ms, anchor_redial_max_ms) else backoff_ms;
                self.redial.put(self.allocator, d.entry.id, .{ .at_ms = now + wait_ms, .failures = failures }) catch {};
            },
        };
        return false;
    }

    /// Makes every device due at once: it was this one that was cut off.
    fn forgetDialFailures(self: *Reconnect) void {
        self.redial.clearRetainingCapacity();
        self.connection_manager.clearAllBackoff();
        self.discovery_node.forgetRelayMisses();
        if (self.block_manager.fetcher) |*f| f.clearAllBackoff();
    }

    /// Keeps redial state only for devices still in `entries`, so the map
    /// cannot outgrow the list it is keyed from. On allocation failure the
    /// old map stays as it is.
    fn pruneRedial(self: *Reconnect, entries: []const net.discovery.known_peers.Entry) void {
        var kept: std.AutoHashMapUnmanaged(net.id.NodeID, Redial) = .empty;
        for (entries) |e| {
            const r = self.redial.get(e.id) orelse continue;
            kept.put(self.allocator, e.id, r) catch {
                kept.deinit(self.allocator);
                return;
            };
        }
        self.redial.deinit(self.allocator);
        self.redial = kept;
    }

    /// Adds what the routing table knows to the remembered devices.
    fn rememberPeers(self: *Reconnect) void {
        const peers = blk: {
            self.discovery_node.mutex.lock();
            defer self.discovery_node.mutex.unlock();
            break :blk self.discovery_node.routing_table.getAllPeers() catch return;
        };
        defer self.discovery_node.routing_table.allocator.free(peers);
        var changed = self.known_peers.merge(peers) catch return;
        // Revoked devices: not dialed again, through a relay or otherwise.
        var revoked: [net.discovery.Node.max_revoked_queue]net.id.NodeID = undefined;
        for (revoked[0..self.discovery_node.takeRevoked(&revoked)]) |id| {
            if (self.known_peers.forget(id)) changed = true;
            _ = self.redial.remove(id);
        }
        // Devices reached only through a relay are never in the routing
        // table: remembered without addresses, dialed through a relay.
        if (self.connection_manager.liveConnections(self.allocator)) |conns| {
            defer {
                for (conns) |c| c.deinit();
                self.allocator.free(conns);
            }
            const now = sync.timestamp();
            for (conns) |c| {
                if (!c.getPeerAddress().isUnspecified()) continue;
                if (self.known_peers.rememberReached(c.getRemoteNodeID(), now) catch false) changed = true;
            }
        } else |_| {}
        self.publishKnown(false);
        // When they were last seen changes on every round: worth a write
        // now and then, or a restart shows them as gone for days.
        const now_ms = sync.monotonicMillis();
        if (now_ms - self.saved_at_ms > save_seen_ms) changed = true;
        if (!changed) return;
        self.known_peers.save() catch |err| {
            std.debug.print("Saving known devices failed: {any}\n", .{err});
            return;
        };
        self.saved_at_ms = now_ms;
    }

    /// Whether this device joined another network since the last call. What
    /// failed from the old one is then forgotten.
    fn networkChanged(self: *Reconnect) bool {
        const changes = self.connection_manager.network_changes.load(.acquire);
        if (changes == self.network_changes) return false;
        self.network_changes = changes;
        self.forgetDialFailures();
        return true;
    }

    /// Sleeps until the next maintenance round: `total_ns`, or sooner when a
    /// connection closed (a frozen app's sockets, a relay gone), so devices
    /// come back in seconds, 3 s after the last round at least; at once when
    /// this device changed networks.
    fn sleepUntilNextRound(self: *Reconnect, total_ns: u64) enum { stopped, due, asked, new_network } {
        const began = sync.monotonicMillis();
        const end = began + @as(i64, @intCast(total_ns / std.time.ns_per_ms));
        while (true) {
            if (!self.isRunning()) return .stopped;
            if (self.networkChanged()) return .new_network;
            if (self.greet.swap(false, .acq_rel)) {
                // Awake again: what failed at rest, when the system may cut
                // an app off, says nothing about the others.
                if (!self.connection_manager.resting.load(.acquire)) self.forgetDialFailures();
                return .asked;
            }
            // One lost during the round before counts too.
            const lost = self.connection_manager.lost.load(.monotonic);
            const until = if (lost != self.lost_seen) @min(end, began + 3000) else end;
            const left = until - sync.monotonicMillis();
            if (left <= 0) {
                self.lost_seen = lost;
                return .due;
            }
            self.alarm.wait(@as(u64, @intCast(left)) * std.time.ns_per_ms);
        }
    }

    /// Sleeps up to `total_ns`, waking early when bootstrapping is cancelled.
    /// Returns whether bootstrapping is still running.
    fn sleepWhileBootstrapping(self: *Reconnect, total_ns: u64) bool {
        const end = sync.monotonicMillis() + @as(i64, @intCast(total_ns / std.time.ns_per_ms));
        while (self.isRunning()) {
            const left = end - sync.monotonicMillis();
            if (left <= 0) return true;
            self.alarm.wait(@as(u64, @intCast(left)) * std.time.ns_per_ms);
        }
        return false;
    }

    const bootstrap_head_start_ms: i64 = 500;

    /// The configured bootstrap peers, dialed together.
    const BootstrapPeers = struct {
        owner: *Reconnect,
        swarm_key: []const u8,
        pending: std.ArrayList(Pending) = .empty,
        /// Whether a dialOnTheSide is over.
        dialed: std.atomic.Value(bool) = .init(false),
        /// Other devices that answered.
        reached: std.atomic.Value(usize) = .init(0),

        /// `done`: reached, or never will be (malformed, this device).
        const Pending = struct { url: []const u8, done: bool = false };
        const max_attempts = 5;

        fn dialOnTheSide(peers: *BootstrapPeers) void {
            _ = peers.dial();
            peers.dialed.store(true, .release);
        }

        /// Until dialOnTheSide is over, `max_ms` at most.
        fn waitForDial(peers: *BootstrapPeers, max_ms: i64) void {
            const deadline = sync.monotonicMillis() + max_ms;
            while (!peers.dialed.load(.acquire) and sync.monotonicMillis() < deadline) sync.sleep(10 * std.time.ns_per_ms);
        }

        /// Tries every one not reached yet, once. Returns whether any answered.
        fn dial(peers: *BootstrapPeers) bool {
            const before = peers.reached.load(.acquire);
            sync.parallelFor(max_parallel_dials, peers.pending.items.len, peers, connect);
            return peers.reached.load(.acquire) > before;
        }

        /// The other attempts, a second apart, until all answered. Returns
        /// whether any did.
        fn retry(peers: *BootstrapPeers) bool {
            var any = false;
            for (1..max_attempts) |_| {
                if (peers.left() == 0) break;
                if (!peers.owner.sleepWhileBootstrapping(1 * std.time.ns_per_s)) break;
                if (peers.dial()) any = true;
            }
            for (peers.pending.items) |p| if (!p.done) {
                std.debug.print("Failed to connect to bootstrap peer {s} after {d} attempts\n", .{ p.url, max_attempts });
            };
            return any;
        }

        fn left(peers: *const BootstrapPeers) usize {
            var n: usize = 0;
            for (peers.pending.items) |p| n += @intFromBool(!p.done);
            return n;
        }

        fn connect(peers: *BootstrapPeers, i: usize) void {
            const p = &peers.pending.items[i];
            if (p.done or !peers.owner.isRunning()) return;
            const address = parseBootstrapUrl(p.url) orelse {
                p.done = true; // never will be one
                return;
            };
            std.debug.print("Bootstrapping: Connecting to {s}...\n", .{p.url});
            const conn = peers.owner.connection_manager.connectToPeer(address, peers.swarm_key, null) catch |err| {
                std.debug.print("Bootstrap peer {s}: {any}\n", .{ p.url, err });
                return;
            };
            defer conn.deinit();
            p.done = true;
            // Its own address, in a list every device has: no way to others.
            if (conn.getRemoteNodeID().eql(peers.owner.connection_manager.node_id)) return;

            _ = peers.reached.fetchAdd(1, .acq_rel);
            std.debug.print("Successfully connected to bootstrap peer: {s}\n", .{p.url});
            const discovery_node = peers.owner.discovery_node;
            discovery_node.noteAnchor(conn.getRemoteNodeID());
            discovery_node.ping(conn) catch {};

            // Request AutoNAT dial-back
            discovery_node.checkReachability(conn) catch |err| {
                std.debug.print("AutoNAT request failed: {any}\n", .{err});
            };
        }
    };

    /// Parses "tcp://host:port" or "host:port"; logs and returns null if invalid.
    fn parseBootstrapUrl(peer_url: []const u8) ?net.compat.Address {
        var addr_part = peer_url;
        if (std.mem.startsWith(u8, addr_part, "tcp://")) {
            addr_part = addr_part[6..];
        }

        const colon_idx = std.mem.lastIndexOfScalar(u8, addr_part, ':') orelse {
            std.debug.print("Invalid bootstrap peer URL: {s}\n", .{peer_url});
            return null;
        };
        const host = addr_part[0..colon_idx];
        const port = std.fmt.parseInt(u16, addr_part[colon_idx + 1 ..], 10) catch {
            std.debug.print("Invalid port in bootstrap peer URL: {s}\n", .{peer_url});
            return null;
        };

        return net.compat.Address.parseIp(host, port) catch {
            std.debug.print("Failed to parse IP for bootstrap peer: {s}\n", .{peer_url});
            return null;
        };
    }
};

test "pruneRedial keeps state only for remembered devices" {
    const gpa = std.testing.allocator;
    var node: Reconnect = undefined;
    node.allocator = gpa;
    node.redial = .empty;
    defer node.redial.deinit(gpa);

    const kept_id = net.id.NodeID{ .bytes = [_]u8{1} ** 32 };
    const gone_id = net.id.NodeID{ .bytes = [_]u8{2} ** 32 };
    try node.redial.put(gpa, kept_id, .{ .at_ms = 5, .failures = 2 });
    try node.redial.put(gpa, gone_id, .{ .at_ms = 9, .failures = 1 });

    const entries = [_]net.discovery.known_peers.Entry{.{ .id = kept_id, .last_seen = 0 }};
    node.pruneRedial(&entries);

    try std.testing.expectEqual(@as(usize, 1), node.redial.count());
    const r = node.redial.get(kept_id).?;
    try std.testing.expectEqual(@as(i64, 5), r.at_ms);
    try std.testing.expectEqual(@as(u8, 2), r.failures);
}
