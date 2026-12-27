const sync = @import("../../sync.zig");
const std = @import("std");
const id = @import("../id.zig");
const kbucket = @import("kbucket.zig");
const rpc = @import("rpc.zig");
const network = @import("../transport/mod.zig");

/// Peers one lookup asks at once. A device that is off takes seconds to give
/// up on; the others go on meanwhile.
pub const Alpha = 8;

/// State for an iterative lookup of a NodeID.
/// Most peers one lookup asks (a few rounds of Alpha around the K closest).
pub const max_queries = 4 * kbucket.K;

pub const LookupState = struct {
    allocator: std.mem.Allocator,
    target: id.NodeID,
    /// List of peers sorted by distance to target.
    best_peers: std.ArrayListUnmanaged(LookupPeer),
    /// Set of Peer IDs we've already successfully queried.
    queried: std.AutoHashMapUnmanaged(id.NodeID, void),
    /// Set of Peer IDs currently being queried.
    in_flight: std.AutoHashMapUnmanaged(id.NodeID, void),
    /// Set of Peer IDs that failed to respond.
    failed: std.AutoHashMapUnmanaged(id.NodeID, void),
    /// What was looked for is found: nobody else is asked.
    stopped: bool = false,
    /// Out of memory: the lookup ended early, whoever started it is told.
    failure: ?std.mem.Allocator.Error = null,
    mutex: sync.Mutex = .{},
    /// Something takeNext waits for happened. Goes with `mutex`.
    news: sync.Condition = .{},

    pub const LookupPeer = struct {
        info: kbucket.PeerInfo,
        queried: bool = false,
        replied: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, target: id.NodeID, initial_peers: []const kbucket.PeerInfo) !LookupState {
        var self = LookupState{
            .allocator = allocator,
            .target = target,
            .best_peers = try std.ArrayListUnmanaged(LookupPeer).initCapacity(allocator, initial_peers.len),
            .queried = .{},
            .in_flight = .{},
            .failed = .{},
        };

        for (initial_peers) |info| {
            try self.addPeer(info);
        }

        return self;
    }

    pub fn deinit(self: *LookupState) void {
        self.best_peers.deinit(self.allocator);
        self.queried.deinit(self.allocator);
        self.in_flight.deinit(self.allocator);
        self.failed.deinit(self.allocator);
    }

    pub fn addPeer(self: *LookupState, info: kbucket.PeerInfo) std.mem.Allocator.Error!void {
        std.debug.assert(self.best_peers.items.len < 1000);

        if (self.queried.contains(info.id) or self.failed.contains(info.id)) return;

        // Don't add if already in best_peers
        for (self.best_peers.items) |p| {
            if (p.info.id.eql(info.id)) return;
        }

        try self.best_peers.append(self.allocator, .{ .info = info });
        self.sortPeers();
    }

    fn sortPeers(self: *LookupState) void {
        const Context = struct {
            target: id.NodeID,
            pub fn lessThan(ctx: @This(), a: LookupPeer, b: LookupPeer) bool {
                const dist_a = a.info.id.distance(ctx.target);
                const dist_b = b.info.id.distance(ctx.target);
                for (0..32) |i| {
                    if (dist_a.bytes[i] < dist_b.bytes[i]) return true;
                    if (dist_a.bytes[i] > dist_b.bytes[i]) return false;
                }
                return false;
            }
        };

        std.mem.sort(LookupPeer, self.best_peers.items, Context{ .target = self.target }, Context.lessThan);
    }

    /// The next peer to ask, marked in flight: the caller reports its reply
    /// or failure. Waits while there is none but an answer under way may
    /// still name some. Null: the lookup is over.
    pub fn takeNext(self: *LookupState) ?kbucket.PeerInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.enoughLocked()) return null;
            for (self.best_peers.items) |p| {
                if (p.queried or self.in_flight.contains(p.info.id)) continue;
                self.in_flight.put(self.allocator, p.info.id, {}) catch |err| {
                    self.failLocked(err);
                    return null;
                };
                return p.info;
            }
            if (self.in_flight.count() == 0) return null;
            self.news.wait(&self.mutex);
        }
    }

    /// Caller holds `mutex`.
    fn failLocked(self: *LookupState, err: std.mem.Allocator.Error) void {
        self.failure = err;
        self.stopped = true;
        self.news.broadcast();
    }

    /// Ends the lookup: takeNext hands out no more peers.
    pub fn stop(self: *LookupState) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopped = true;
        self.news.broadcast();
    }

    pub fn reportReply(self: *LookupState, sender_id: id.NodeID, closer_peers: []const kbucket.PeerInfo) std.mem.Allocator.Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        defer self.news.broadcast();
        // Who was asked can't be told any more.
        errdefer |err| self.failLocked(err);

        _ = self.in_flight.remove(sender_id);
        try self.queried.put(self.allocator, sender_id, {});

        for (self.best_peers.items) |*p| {
            if (p.info.id.eql(sender_id)) {
                p.queried = true;
                p.replied = true;
                break;
            }
        }

        for (closer_peers) |info| {
            try self.addPeer(info);
        }

        // Keep only top K results
        if (self.best_peers.items.len > kbucket.K) {
            self.best_peers.shrinkAndFree(self.allocator, kbucket.K);
        }
    }

    pub fn reportFailure(self: *LookupState, sender_id: id.NodeID) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        defer self.news.broadcast();

        _ = self.in_flight.remove(sender_id);
        self.failed.put(self.allocator, sender_id, {}) catch |err| self.failLocked(err);

        // Remove from best_peers
        for (self.best_peers.items, 0..) |p, i| {
            if (p.info.id.eql(sender_id)) {
                _ = self.best_peers.orderedRemove(i);
                break;
            }
        }
    }

    /// Peers asked so far, answered, failed or in flight. Caller holds `mutex`.
    fn askedLocked(self: *LookupState) usize {
        return self.queried.count() + self.failed.count() + self.in_flight.count();
    }

    /// Whether nobody else needs asking: found, the K closest have all
    /// replied, or max_queries were asked, so that a network that keeps
    /// answering with new peers (churn, or a hostile one) can't keep a
    /// lookup going forever. Caller holds `mutex`.
    fn enoughLocked(self: *LookupState) bool {
        std.debug.assert(self.best_peers.items.len <= 1000);
        if (self.stopped or self.askedLocked() >= max_queries) return true;
        var replied: usize = 0;
        for (self.best_peers.items) |p| replied += @intFromBool(p.replied);
        return replied >= kbucket.K;
    }
};
