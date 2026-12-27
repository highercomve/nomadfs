const sync = @import("../../sync.zig");
const std = @import("std");
const network = @import("interface.zig");
const compat = @import("../compat.zig");

pub const Version = 0;

pub const Type = enum(u8) {
    DATA = 0,
    WINDOW_UPDATE = 1,
    PING = 2,
    GO_AWAY = 3,
};

pub const Flags = struct {
    pub const SYN: u16 = 1;
    pub const ACK: u16 = 2;
    pub const FIN: u16 = 4;
    pub const RST: u16 = 8;
};

pub const Header = struct {
    version: u8 = Version,
    type: Type,
    flags: u16,
    stream_id: u32,
    length: u32,

    pub fn encode(self: Header, buffer: *[12]u8) void {
        buffer[0] = self.version;
        buffer[1] = @intFromEnum(self.type);
        std.mem.writeInt(u16, buffer[2..4], self.flags, .big);
        std.mem.writeInt(u32, buffer[4..8], self.stream_id, .big);
        std.mem.writeInt(u32, buffer[8..12], self.length, .big);
    }

    /// Decodes a peer-supplied header. Unknown versions and frame types are
    /// rejected instead of being cast into the `Type` enum.
    pub fn decode(buffer: [12]u8) error{InvalidFrame}!Header {
        if (buffer[0] != Version) return error.InvalidFrame;
        if (buffer[1] > @intFromEnum(Type.GO_AWAY)) return error.InvalidFrame;
        return .{
            .version = buffer[0],
            .type = @enumFromInt(buffer[1]),
            .flags = std.mem.readInt(u16, buffer[2..4], .big),
            .stream_id = std.mem.readInt(u32, buffer[4..8], .big),
            .length = std.mem.readInt(u32, buffer[8..12], .big),
        };
    }
};

/// 1 MiB: the largest block (FastCDC's maximum chunk) fits in one window,
/// so a block reply never stalls waiting for a window update.
pub const InitialWindowSize: u32 = 1024 * 1024;

/// Upper bound on live streams per session, in both directions. Together with
/// the receive window this caps buffered receive data per session at
/// MaxStreams * InitialWindowSize (64 MiB).
pub const MaxStreams: u32 = 64;
pub const close_timeout_ms: i64 = 30_000;

/// A single logical stream within a Yamux session.
///
/// Ownership: the session owns the allocation. The user that obtained the
/// stream (newStream/acceptStream) must call streamClose exactly once and must
/// not touch the stream afterwards. The session frees the stream once both the
/// local side has closed it and the peer has sent FIN/RST, or on deinit.
pub const YamuxStream = struct {
    id: u32,
    session: *Session,
    incoming_data: std.ArrayListUnmanaged(u8),
    read_index: usize = 0,
    remote_window: u32, // How much we can send to peer
    local_window: u32, // How much peer can send to us
    /// Read but not yet returned to the peer as window: updates go out in
    /// batches of half a window instead of one per read.
    unacked: u32 = 0,
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    write_cond: sync.Condition = .{},
    /// The local user called streamClose and no longer references the stream.
    local_closed: bool = false,
    closed_at_ms: i64 = 0,
    reader_active: bool = false,
    /// The peer sent FIN or RST; no more data will arrive.
    remote_closed: bool = false,
    /// The peer sent RST or the session shut down; writes fail.
    reset: bool = false,
    /// Bound on each blocking read/write in milliseconds; 0 = unbounded.
    timeout_ms: u32 = 0,

    /// Waits on `cond` until woken or the deadline passes. Caller holds
    /// `mutex` and re-checks its predicate.
    fn waitUntil(self: *YamuxStream, cond: *sync.Condition, deadline_ms: ?i64) error{Timeout}!void {
        const until = deadline_ms orelse return cond.wait(&self.mutex);
        const now = sync.monotonicMillis();
        if (now >= until) return error.Timeout;
        cond.timedWait(&self.mutex, @as(u64, @intCast(until - now)) * std.time.ns_per_ms);
    }

    fn deadlineFromNow(self: *const YamuxStream) ?i64 {
        if (self.timeout_ms == 0) return null;
        return sync.monotonicMillis() + self.timeout_ms;
    }

    pub fn init(allocator: std.mem.Allocator, id: u32, session: *Session) YamuxStream {
        _ = allocator;
        return .{
            .id = id,
            .session = session,
            .incoming_data = .empty,
            .read_index = 0,
            .remote_window = InitialWindowSize,
            .local_window = InitialWindowSize,
        };
    }

    pub fn deinit(self: *YamuxStream, allocator: std.mem.Allocator) void {
        self.incoming_data.deinit(allocator);
    }
};

/// A session silent this long sends a PING (any frame back counts as an
/// answer). Below the NAT timeouts of carriers and home routers.
pub const keepalive_idle_ms: i64 = 15 * std.time.ms_per_s;
/// Nothing received for this long: the peer or the path is gone (a NAT
/// that dropped the mapping, a phone that slept), though no reset came.
pub const keepalive_dead_ms: i64 = 45 * std.time.ms_per_s;

/// The same while either device rests (Session.resting): each PING wakes a
/// phone's radio for seconds. Still below the minutes after which networks
/// forget an idle TCP connection.
pub const resting_idle_ms: i64 = 60 * std.time.ms_per_s;
pub const resting_dead_ms: i64 = 150 * std.time.ms_per_s;

/// Resets owed to the peer for reaped streams, at most: one per tracked
/// stream, the most reapClosed can free in a round.
pub const max_pending_resets = MaxStreams * 2;

/// Lock order: Session.mutex before YamuxStream.mutex. Session.write_mutex is
/// never waited for with another lock held, so a blocked transport write never
/// stalls frame dispatch or stream bookkeeping. (flushResets takes
/// Session.mutex briefly after a successful tryLock of write_mutex: nobody
/// waits for write_mutex holding Session.mutex, so that can't deadlock.)
pub const Session = struct {
    allocator: std.mem.Allocator,
    next_stream_id: u32,
    transport: network.Stream,
    streams: std.AutoHashMapUnmanaged(u32, *YamuxStream),
    accept_queue: std.ArrayListUnmanaged(*YamuxStream),
    mutex: sync.Mutex = .{},
    write_mutex: sync.Mutex = .{},
    /// A frame's header and payload, assembled for one transport write
    /// (guarded by write_mutex).
    write_buffer: std.ArrayListUnmanaged(u8) = .empty,
    accept_cond: sync.Condition = .{},
    accept_waiters: usize = 0,
    is_server: bool,
    closed: bool = false,
    /// The peer sent GO_AWAY: no new streams, existing streams keep working.
    go_away: bool = false,
    /// This device or the peer is a phone at rest: fewer PINGs, more
    /// patience.
    resting: std.atomic.Value(bool) = .init(false),
    /// When that ended (monotonic ms): the silence before it is no sign of
    /// a dead peer.
    woke_ms: std.atomic.Value(i64) = .init(std.math.minInt(i64) / 2),
    /// When a frame last arrived (monotonic ms): written by the reader.
    last_rx_ms: std.atomic.Value(i64) = .init(0),
    /// When keepAlive last sent a PING; only keepAlive's caller touches it.
    last_ping_ms: i64 = 0,
    /// Reaped streams whose RST hasn't gone out yet: cleanup never waits
    /// for another writer, so a busy session sends them on a later round
    /// (guarded by mutex).
    pending_resets: [max_pending_resets]u32 = undefined,
    pending_reset_count: usize = 0,
    /// Stream ends (FIN) that couldn't be written at once because another
    /// writer held the lock: sent with the pending resets. Guarded by
    /// `mutex`, bounded like them.
    pending_fins: [max_pending_resets]u32 = undefined,
    pending_fin_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, transport: network.Stream, is_server: bool) !*Session {
        const self = try allocator.create(Session);
        self.* = .{
            .allocator = allocator,
            .next_stream_id = if (is_server) 2 else 1,
            .transport = transport,
            .streams = .empty,
            .accept_queue = .empty,
            .accept_waiters = 0,
            .is_server = is_server,
            .closed = false,
            .last_rx_ms = .init(sync.monotonicMillis()),
        };
        return self;
    }

    /// Frees the session and every stream it still owns. The run() thread must
    /// have been joined and no user may still hold a stream.
    pub fn deinit(self: *Session) void {
        self.close();

        var it = self.streams.valueIterator();
        while (it.next()) |stream| {
            stream.*.deinit(self.allocator);
            self.allocator.destroy(stream.*);
        }
        self.streams.deinit(self.allocator);
        self.accept_queue.deinit(self.allocator);
        self.write_buffer.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Marks the session closed and wakes every waiter. Does not free memory.
    pub fn close(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return;
        self.closed = true;

        self.accept_cond.broadcast();

        var it = self.streams.valueIterator();
        while (it.next()) |entry| {
            const stream = entry.*;
            stream.mutex.lock();
            defer stream.mutex.unlock();
            stream.reset = true;
            stream.cond.broadcast();
            stream.write_cond.broadcast();
        }
    }

    /// Active streams exclude locally released streams.
    pub fn streamCount(self: *Session) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.activeCountLocked();
    }

    fn activeCountLocked(self: *Session) usize {
        var count: usize = 0;
        var it = self.streams.valueIterator();
        while (it.next()) |entry| {
            const stream = entry.*;
            stream.mutex.lock();
            if (!stream.local_closed) count += 1;
            stream.mutex.unlock();
        }
        return count;
    }

    pub fn reapClosed(self: *Session, now_ms: i64) void {
        // Total tracked streams are bounded, including closed tombstones.
        var ids: [MaxStreams * 2]u32 = undefined;
        var count: usize = 0;
        self.mutex.lock();
        var it = self.streams.valueIterator();
        while (it.next()) |entry| {
            const stream = entry.*;
            stream.mutex.lock();
            const expired = stream.local_closed and !stream.reader_active and
                now_ms - stream.closed_at_ms >= close_timeout_ms;
            stream.mutex.unlock();
            if (expired) {
                ids[count] = stream.id;
                count += 1;
            }
        }
        for (ids[0..count]) |stream_id| {
            self.destroyStreamLocked(self.streams.get(stream_id).?);
            // Full only if the peer never let a write through for many
            // rounds: the session is as good as dead then, and its
            // keepalive closes it.
            if (self.pending_reset_count < self.pending_resets.len) {
                self.pending_resets[self.pending_reset_count] = stream_id;
                self.pending_reset_count += 1;
            }
        }
        self.mutex.unlock();
        self.flushResets();
    }

    /// Sends the pending resets, unless another frame is being written:
    /// the connection manager's maintenance thread calls this, and a write
    /// stuck on a dead path mustn't hold it. The resets wait for the next
    /// round then.
    fn flushResets(self: *Session) void {
        if (!self.write_mutex.tryLock()) return;
        defer self.write_mutex.unlock();
        var ids: [max_pending_resets]u32 = undefined;
        var fins: [max_pending_resets]u32 = undefined;
        var fin_count: usize = 0;
        const count = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const n = if (self.closed) 0 else self.pending_reset_count;
            @memcpy(ids[0..n], self.pending_resets[0..n]);
            self.pending_reset_count = 0;
            fin_count = if (self.closed) 0 else self.pending_fin_count;
            @memcpy(fins[0..fin_count], self.pending_fins[0..fin_count]);
            self.pending_fin_count = 0;
            break :blk n;
        };
        for (ids[0..count]) |stream_id| {
            // A failed write means the transport is gone: the rest would
            // fail too, and the session closes.
            self.writeFrameLocked(.{ .type = .WINDOW_UPDATE, .flags = Flags.RST, .stream_id = stream_id, .length = 0 }, &.{}) catch return;
        }
        for (fins[0..fin_count]) |stream_id| {
            self.writeFrameLocked(.{ .type = .DATA, .flags = Flags.FIN, .stream_id = stream_id, .length = 0 }, &.{}) catch return;
        }
    }

    /// Writes a stream's FIN if the writer is free, else keeps it for the
    /// next flush: a shutdown never waits behind a write stuck on a stalled
    /// link.
    fn sendFin(self: *Session, stream_id: u32) void {
        if (self.write_mutex.tryLock()) {
            defer self.write_mutex.unlock();
            self.writeFrameLocked(.{ .type = .DATA, .flags = Flags.FIN, .stream_id = stream_id, .length = 0 }, &.{}) catch {};
            return;
        }
        self.queueFin(stream_id);
    }

    /// Keeps a stream's FIN for the next flush (`flushResets`, on this
    /// session's own maintenance), writing nothing now.
    fn queueFin(self: *Session, stream_id: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed or self.pending_fin_count == self.pending_fins.len) return;
        self.pending_fins[self.pending_fin_count] = stream_id;
        self.pending_fin_count += 1;
    }

    pub fn isClosed(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.closed or self.go_away;
    }

    pub fn newStream(self: *Session) !*YamuxStream {
        self.reapClosed(sync.monotonicMillis());
        const stream_ptr = try self.allocator.create(YamuxStream);

        {
            self.mutex.lock();
            defer self.mutex.unlock();
            errdefer self.allocator.destroy(stream_ptr);

            if (self.closed or self.go_away) return error.SessionClosed;
            if (self.activeCountLocked() >= MaxStreams or self.streams.count() >= MaxStreams * 2) return error.TooManyStreams;
            if (self.next_stream_id > std.math.maxInt(u32) - 2) return error.StreamIdsExhausted;

            stream_ptr.* = YamuxStream.init(self.allocator, self.next_stream_id, self);
            try self.streams.put(self.allocator, stream_ptr.id, stream_ptr);
            self.next_stream_id += 2;
        }

        self.writeFrame(.{
            .type = .DATA,
            .flags = Flags.SYN,
            .stream_id = stream_ptr.id,
            .length = 0,
        }, &.{}) catch |err| {
            // The stream is already visible to the read loop, so release it
            // through the regular close path rather than freeing it here.
            streamClose(stream_ptr);
            return err;
        };

        return stream_ptr;
    }

    pub fn acceptStream(self: *Session) !*YamuxStream {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.accept_waiters += 1;
        defer self.accept_waiters -= 1;

        while (self.accept_queue.items.len == 0) {
            if (self.closed) return error.SessionClosed;
            self.accept_cond.wait(&self.mutex);
        }
        return self.accept_queue.orderedRemove(0);
    }

    /// Read loop - must be called from a dedicated thread.
    pub fn run(self: *Session) void {
        defer self.close();

        var header_buf: [12]u8 = undefined;
        while (true) {
            compat.readFull(self.transport, &header_buf) catch |err| {
                if (err != error.EndOfStream and err != error.NotOpenForReading and err != error.ConnectionResetByPeer and err != error.BrokenPipe) {
                    std.debug.print("YamuxSession transport read error: {any}\n", .{err});
                }
                return;
            };
            self.last_rx_ms.store(sync.monotonicMillis(), .monotonic);

            self.handleFrame(&header_buf) catch |err| {
                std.debug.print("YamuxSession frame handling error: {any}\n", .{err});
                return;
            };
        }
    }

    fn handleFrame(self: *Session, header_buf: *const [12]u8) !void {
        const header = try Header.decode(header_buf.*);

        switch (header.type) {
            .DATA => try self.handleData(header),
            .WINDOW_UPDATE => {
                try self.handleWindowUpdate(header);
                if (header.flags & (Flags.FIN | Flags.RST) != 0) {
                    self.remoteClose(header.stream_id, header.flags & Flags.RST != 0);
                }
            },
            .PING => {
                // If it's a request (no ACK flag), send it back.
                // An ACK is ignored for now (no PING tracker).
                if (header.flags & Flags.ACK == 0) {
                    var resp = header;
                    resp.flags |= Flags.ACK;
                    try self.writeFrame(resp, &.{});
                }
            },
            .GO_AWAY => {
                self.mutex.lock();
                defer self.mutex.unlock();
                self.go_away = true;
                self.accept_cond.broadcast();
            },
        }
    }

    const DataTarget = union(enum) {
        stream: *YamuxStream,
        discard,
        refuse,
    };

    /// Resolves the stream a DATA frame belongs to, creating it for a valid
    /// incoming SYN. A returned stream has remote_closed == false; only this
    /// (run) thread sets remote_closed, so the stream cannot be freed until
    /// this thread calls remoteClose.
    fn dataTarget(self: *Session, header: Header) !DataTarget {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.streams.get(header.stream_id)) |stream| {
            stream.mutex.lock();
            defer stream.mutex.unlock();
            if (stream.remote_closed) return .discard;
            stream.reader_active = true;
            return .{ .stream = stream };
        }

        const is_incoming = if (self.is_server) (header.stream_id % 2 != 0) else (header.stream_id % 2 == 0);
        if (!is_incoming or header.flags & Flags.SYN == 0) return .discard;
        if (self.closed) return .discard;
        if (self.activeCountLocked() >= MaxStreams or self.streams.count() >= MaxStreams * 2) return .refuse;

        try self.streams.ensureUnusedCapacity(self.allocator, 1);
        try self.accept_queue.ensureUnusedCapacity(self.allocator, 1);
        const new_s = try self.allocator.create(YamuxStream);
        new_s.* = YamuxStream.init(self.allocator, header.stream_id, self);
        new_s.reader_active = true;
        self.streams.putAssumeCapacity(header.stream_id, new_s);
        self.accept_queue.appendAssumeCapacity(new_s);
        self.accept_cond.signal();
        return .{ .stream = new_s };
    }

    fn handleData(self: *Session, header: Header) !void {
        const stream = switch (try self.dataTarget(header)) {
            .stream => |s| s,
            .discard => return self.discardBytes(header.length),
            .refuse => {
                try self.discardBytes(header.length);
                return self.writeFrame(.{
                    .type = .WINDOW_UPDATE,
                    .flags = Flags.RST,
                    .stream_id = header.stream_id,
                    .length = 0,
                }, &.{});
            },
        };

        defer self.finishData(stream);

        // Enforce the receive window before reading any payload, so a peer
        // can never make us buffer more than InitialWindowSize per stream.
        var keep_data: bool = undefined;
        {
            stream.mutex.lock();
            defer stream.mutex.unlock();
            if (header.length > stream.local_window) return error.WindowExceeded;
            stream.local_window -= header.length;
            keep_data = !stream.local_closed;
        }

        var chunk: [64 * 1024]u8 = undefined;
        var remaining: u32 = header.length;
        while (remaining > 0) {
            const n: u32 = @min(remaining, @as(u32, chunk.len));
            try compat.readFull(self.transport, chunk[0..n]);
            // Every byte proves the path alive, not only a frame's header:
            // a 1 MiB frame takes longer than the keepalive on a slow link.
            self.last_rx_ms.store(sync.monotonicMillis(), .monotonic);
            remaining -= n;
            if (!keep_data) continue;

            stream.mutex.lock();
            defer stream.mutex.unlock();
            if (!stream.local_closed) try stream.incoming_data.appendSlice(self.allocator, chunk[0..n]);
            stream.cond.broadcast();
        }

        if (header.flags & (Flags.FIN | Flags.RST) != 0) {
            self.remoteClose(header.stream_id, header.flags & Flags.RST != 0);
        }
    }

    fn finishData(self: *Session, stream: *YamuxStream) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        stream.mutex.lock();
        stream.reader_active = false;
        const release = stream.local_closed and stream.remote_closed;
        stream.mutex.unlock();
        if (release) self.destroyStreamLocked(stream);
    }

    fn handleWindowUpdate(self: *Session, header: Header) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const stream = self.streams.get(header.stream_id) orelse return;
        stream.mutex.lock();
        defer stream.mutex.unlock();
        stream.remote_window = std.math.add(u32, stream.remote_window, header.length) catch
            return error.WindowOverflow;
        stream.write_cond.broadcast();
    }

    /// Records FIN/RST from the peer and frees the stream if the local side is
    /// already done with it.
    fn remoteClose(self: *Session, stream_id: u32, is_reset: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const stream = self.streams.get(stream_id) orelse return;
        var release = false;
        {
            stream.mutex.lock();
            defer stream.mutex.unlock();
            stream.remote_closed = true;
            if (is_reset) stream.reset = true;
            stream.cond.broadcast();
            stream.write_cond.broadcast();
            release = stream.local_closed and !stream.reader_active;
        }
        if (release) self.destroyStreamLocked(stream);
    }

    /// Caller holds self.mutex and nobody else references the stream.
    fn destroyStreamLocked(self: *Session, stream: *YamuxStream) void {
        _ = self.streams.remove(stream.id);
        stream.deinit(self.allocator);
        self.allocator.destroy(stream);
    }

    /// Keeps an idle session's path open and notices a dead one: a PING
    /// when nothing arrived for keepalive_idle_ms, and false once nothing
    /// arrived for keepalive_dead_ms (the caller closes the connection).
    /// Called every few seconds from one thread (the connection manager).
    pub fn keepAlive(self: *Session, now_ms: i64) bool {
        switch (self.keepAliveState(now_ms)) {
            .dead => return false,
            .alive => return true,
            .ping => {
                self.sendPing(now_ms);
                return true;
            },
        }
    }

    pub const KeepAlive = enum { alive, ping, dead };

    /// What keepalive needs now, without writing anything: `dead` once
    /// nothing arrived for keepalive_dead_ms, `ping` when idle long enough
    /// and not pinged lately (marked as pinged now), else `alive`. For a
    /// caller that must not block on the write (a relayed session's ping
    /// can wait on the relay's stream window): it sends the ping elsewhere.
    pub fn keepAliveState(self: *Session, now_ms: i64) KeepAlive {
        const resting = self.resting.load(.monotonic);
        const idle_ms = if (resting) resting_idle_ms else keepalive_idle_ms;
        const idle = now_ms - self.last_rx_ms.load(.monotonic);
        // Just out of a rest, a healthy session may have been silent for
        // longer than the usual limit: it is asked first.
        const awake = now_ms - self.woke_ms.load(.monotonic);
        if (idle >= self.deadAfterMs() and (resting or awake >= keepalive_dead_ms - keepalive_idle_ms)) return .dead;
        if (idle < idle_ms or now_ms - self.last_ping_ms < idle_ms) return .alive;
        self.last_ping_ms = now_ms;
        return .ping;
    }

    pub fn setResting(self: *Session, on: bool, now_ms: i64) void {
        if (self.resting.load(.monotonic) and !on) self.woke_ms.store(now_ms, .monotonic);
        self.resting.store(on, .monotonic);
    }

    pub fn deadAfterMs(self: *const Session) i64 {
        return if (self.resting.load(.monotonic)) resting_dead_ms else keepalive_dead_ms;
    }

    /// Writes one PING. Not while another frame is being written: traffic
    /// is flowing then, and a write stuck on a dead path mustn't hold this
    /// caller for it.
    pub fn sendPing(self: *Session, now_ms: i64) void {
        if (!self.write_mutex.tryLock()) return;
        defer self.write_mutex.unlock();
        var h_buf: [12]u8 = undefined;
        const ping = Header{ .type = .PING, .flags = Flags.SYN, .stream_id = 0, .length = @truncate(@as(u64, @bitCast(now_ms))) };
        ping.encode(&h_buf);
        compat.writeFull(self.transport, &h_buf) catch {};
    }

    fn writeFrame(self: *Session, header: Header, payload: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        return self.writeFrameLocked(header, payload);
    }

    /// Caller holds write_mutex.
    fn writeFrameLocked(self: *Session, header: Header, payload: []const u8) !void {
        std.debug.assert(payload.len == header.length or header.type != .DATA);
        var h_buf: [12]u8 = undefined;
        header.encode(&h_buf);

        // One transport write per frame: the header doesn't travel alone.
        defer if (self.write_buffer.capacity > 128 * 1024) self.write_buffer.clearAndFree(self.allocator);
        self.write_buffer.clearRetainingCapacity();
        try self.write_buffer.ensureTotalCapacity(self.allocator, h_buf.len + payload.len);
        self.write_buffer.appendSliceAssumeCapacity(&h_buf);
        self.write_buffer.appendSliceAssumeCapacity(payload);
        try compat.writeFull(self.transport, self.write_buffer.items);
    }

    fn discardBytes(self: *Session, len: u32) !void {
        var buf: [1024]u8 = undefined;
        var remaining = len;
        while (remaining > 0) {
            const to_read = @min(remaining, @as(u32, @intCast(buf.len)));
            try compat.readFull(self.transport, buf[0..to_read]);
            self.last_rx_ms.store(sync.monotonicMillis(), .monotonic);
            remaining -= to_read;
        }
    }

    pub fn streamRead(ctx: *anyopaque, buffer: []u8) anyerror!usize {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        const session = stream.session;

        var to_read: usize = 0;
        var update: u32 = 0;
        {
            stream.mutex.lock();
            defer stream.mutex.unlock();

            const deadline = stream.deadlineFromNow();
            while (stream.incoming_data.items.len - stream.read_index == 0 and
                !stream.remote_closed and !stream.reset and !stream.local_closed)
            {
                try stream.waitUntil(&stream.cond, deadline);
            }

            const available = stream.incoming_data.items.len - stream.read_index;
            if (available == 0) return 0;

            to_read = @min(buffer.len, available);
            @memcpy(buffer[0..to_read], stream.incoming_data.items[stream.read_index .. stream.read_index + to_read]);
            stream.read_index += to_read;

            // Compact if we have too much wasted space
            if (stream.read_index > 4096 and stream.read_index > stream.incoming_data.items.len / 2) {
                const remaining = stream.incoming_data.items.len - stream.read_index;
                if (remaining > 0) {
                    std.mem.copyForwards(u8, stream.incoming_data.items[0..remaining], stream.incoming_data.items[stream.read_index..]);
                }
                stream.incoming_data.shrinkAndFree(session.allocator, remaining);
                stream.read_index = 0;
            }

            // Give the window back in halves: the peer still has at least
            // half a window to send into, and the update costs one frame.
            // to_read <= available <= InitialWindowSize, so this cannot overflow.
            stream.unacked += @intCast(to_read);
            if (stream.unacked >= InitialWindowSize / 2) {
                update = stream.unacked;
                stream.local_window += update;
                stream.unacked = 0;
                std.debug.assert(stream.local_window <= InitialWindowSize);
            }
        }

        if (update > 0) {
            try session.writeFrame(.{
                .type = .WINDOW_UPDATE,
                .flags = 0,
                .stream_id = stream.id,
                .length = update,
            }, &.{});
        }

        return to_read;
    }

    pub fn streamWrite(ctx: *anyopaque, buffer: []const u8) anyerror!usize {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        const session = stream.session;

        var total_sent: usize = 0;
        while (total_sent < buffer.len) {
            var can_send: u32 = 0;
            {
                stream.mutex.lock();
                defer stream.mutex.unlock();
                const deadline = stream.deadlineFromNow();
                while (stream.remote_window == 0 and !stream.local_closed and !stream.reset) {
                    try stream.waitUntil(&stream.write_cond, deadline);
                }
                if (stream.local_closed or stream.reset) return error.StreamClosed;

                can_send = @intCast(@min(buffer.len - total_sent, stream.remote_window));
                stream.remote_window -= can_send;
            }

            try session.writeFrame(.{
                .type = .DATA,
                .flags = 0,
                .stream_id = stream.id,
                .length = can_send,
            }, buffer[total_sent .. total_sent + can_send]);

            total_sent += can_send;
        }

        return total_sent;
    }

    pub fn streamSetTimeout(ctx: *anyopaque, timeout_ms: u32) void {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        stream.mutex.lock();
        defer stream.mutex.unlock();
        stream.timeout_ms = timeout_ms;
    }

    /// Ends the stream locally: blocked reads return what's left then end,
    /// writes fail, and the peer gets FIN (so it closes its side, which
    /// frees ours as usual). The stream stays allocated until streamClose,
    /// so other threads may still be inside read or write.
    pub fn streamShutdown(ctx: *anyopaque) void {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        if (!markShutdown(stream)) return;
        stream.session.sendFin(stream.id);
    }

    /// Like streamShutdown, but the FIN is only queued, never written here:
    /// for a caller that must not wait on the transport at all (a relayed
    /// session closed by the connection manager's one maintenance thread,
    /// whose relay link may be stalled even with the writer free). It goes
    /// out with this session's next flush.
    pub fn streamShutdownQueued(ctx: *anyopaque) void {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        if (!markShutdown(stream)) return;
        stream.session.queueFin(stream.id);
    }

    /// Ends the stream locally and wakes its readers and writers; false if
    /// it was ended already.
    fn markShutdown(stream: *YamuxStream) bool {
        stream.mutex.lock();
        defer stream.mutex.unlock();
        if (stream.reset or stream.local_closed) return false;
        stream.reset = true;
        stream.cond.broadcast();
        stream.write_cond.broadcast();
        return true;
    }

    /// Half-closes the stream and releases the caller's hold on it. The stream
    /// must not be used after this returns.
    pub fn streamClose(ctx: *anyopaque) void {
        const stream: *YamuxStream = @ptrCast(@alignCast(ctx));
        const session = stream.session;
        const id = stream.id;

        var send_fin = false;
        {
            session.mutex.lock();
            defer session.mutex.unlock();

            var release = false;
            {
                stream.mutex.lock();
                defer stream.mutex.unlock();
                if (stream.local_closed) return;
                stream.local_closed = true;
                stream.closed_at_ms = sync.monotonicMillis();
                stream.incoming_data.clearAndFree(session.allocator);
                stream.read_index = 0;
                stream.cond.broadcast();
                stream.write_cond.broadcast();
                send_fin = !stream.reset;
                release = stream.remote_closed and !stream.reader_active;
            }
            if (release) session.destroyStreamLocked(stream);
        }

        if (send_fin) {
            session.writeFrame(.{
                .type = .DATA,
                .flags = Flags.FIN,
                .stream_id = id,
                .length = 0,
            }, &.{}) catch {};
        }
    }
};

test "YamuxStream ring buffer" {
    const allocator = std.testing.allocator;
    // Mock session
    const session = try allocator.create(Session);
    session.* = undefined;
    session.allocator = allocator;
    defer allocator.destroy(session);

    var stream = YamuxStream.init(allocator, 1, session);
    defer stream.deinit(allocator);

    // Test Write
    const data1 = "Hello";
    try stream.incoming_data.appendSlice(allocator, data1);
    try std.testing.expectEqual(data1.len, stream.incoming_data.items.len);
    try std.testing.expectEqual(@as(usize, 0), stream.read_index);

    // Test Read Partial
    var buf: [3]u8 = undefined;
    {
        const available = stream.incoming_data.items.len - stream.read_index;
        const to_read = @min(buf.len, available);
        @memcpy(buf[0..to_read], stream.incoming_data.items[stream.read_index .. stream.read_index + to_read]);
        stream.read_index += to_read;
    }
    try std.testing.expectEqualStrings("Hel", &buf);
    try std.testing.expectEqual(@as(usize, 3), stream.read_index);

    // Test Append more
    const data2 = " World";
    try stream.incoming_data.appendSlice(allocator, data2);
    // "Hello World"
    // index at 3. "lo World" remaining.

    // Test Read Rest
    var buf2: [8]u8 = undefined;
    {
        const available = stream.incoming_data.items.len - stream.read_index;
        const to_read = @min(buf2.len, available);
        @memcpy(buf2[0..to_read], stream.incoming_data.items[stream.read_index .. stream.read_index + to_read]);
        stream.read_index += to_read;
    }
    try std.testing.expectEqualStrings("lo World", &buf2);
    try std.testing.expectEqual(stream.incoming_data.items.len, stream.read_index);

    // Test Compaction logic
    // Force read_index high to trigger compaction (simulate)
    stream.read_index = 5;
    try stream.incoming_data.resize(allocator, 10);
    @memcpy(stream.incoming_data.items[5..10], "ABCDE");

    if (stream.read_index > 0) {
        const remaining = stream.incoming_data.items.len - stream.read_index;
        if (remaining > 0) {
            std.mem.copyForwards(u8, stream.incoming_data.items[0..remaining], stream.incoming_data.items[stream.read_index..]);
        }
        stream.incoming_data.shrinkAndFree(allocator, remaining);
        stream.read_index = 0;
    }

    try std.testing.expectEqualStrings("ABCDE", stream.incoming_data.items);
    try std.testing.expectEqual(@as(usize, 0), stream.read_index);
}

test "locally closed streams release buffers and expire without peer FIN" {
    const Sink = struct {
        resets: usize = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (bytes.len >= 12 and (try Header.decode(bytes[0..12].*)).flags & Flags.RST != 0) self.resets += 1;
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const stream = try session.newStream();
    try stream.incoming_data.appendSlice(std.testing.allocator, "unread payload");
    Session.streamClose(stream);
    try std.testing.expectEqual(@as(usize, 0), stream.incoming_data.capacity);
    try std.testing.expectEqual(@as(usize, 0), session.streamCount());
    session.reapClosed(stream.closed_at_ms + close_timeout_ms - 1);
    try std.testing.expectEqual(@as(usize, 1), session.streams.count());
    // Dispatch pins the stream while a DATA payload is being read.
    stream.reader_active = true;
    session.reapClosed(stream.closed_at_ms + close_timeout_ms);
    try std.testing.expectEqual(@as(usize, 1), session.streams.count());
    stream.reader_active = false;
    session.reapClosed(stream.closed_at_ms + close_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), session.streams.count());
    try std.testing.expectEqual(@as(usize, 1), sink.resets);
    const large = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(large);
    try session.writeFrame(.{ .type = .DATA, .flags = 0, .stream_id = 7, .length = @intCast(large.len) }, large);
    try std.testing.expectEqual(@as(usize, 0), session.write_buffer.capacity);
}

test "reap: a busy writer doesn't block cleanup, and the reset goes out on a later round" {
    const Sink = struct {
        resets: usize = 0,
        reset_id: u32 = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const header = try Header.decode(bytes[0..12].*);
            if (header.flags & Flags.RST != 0) {
                self.resets += 1;
                self.reset_id = header.stream_id;
            }
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const stream = try session.newStream();
    const id = stream.id;
    Session.streamClose(stream);
    const expired = stream.closed_at_ms + close_timeout_ms;

    // Another writer is in the middle of a frame (a write stuck on a slow
    // path, say): with a blocking lock this call would never return.
    session.write_mutex.lock();
    session.reapClosed(expired);
    session.write_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), session.streams.count());
    try std.testing.expectEqual(@as(usize, 0), sink.resets);
    try std.testing.expectEqual(@as(usize, 1), session.pending_reset_count);

    // The next round finds the writer gone and sends the reset it kept.
    session.reapClosed(expired + 1);
    try std.testing.expectEqual(@as(usize, 1), sink.resets);
    try std.testing.expectEqual(id, sink.reset_id);
    try std.testing.expectEqual(@as(usize, 0), session.pending_reset_count);
    // Sent once only.
    session.reapClosed(expired + 2);
    try std.testing.expectEqual(@as(usize, 1), sink.resets);
}

test "shutdown: a busy writer doesn't block it, and the FIN goes out on the next flush" {
    const Sink = struct {
        fins: usize = 0,
        fin_id: u32 = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const header = try Header.decode(bytes[0..12].*);
            if (header.type == .DATA and header.flags & Flags.FIN != 0) {
                self.fins += 1;
                self.fin_id = header.stream_id;
            }
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const stream = try session.newStream();
    // Another writer holds the lock (stuck on a stalled link, say): the
    // shutdown (a dead relayed session closed by the maintenance thread)
    // returns at once and keeps the FIN.
    session.write_mutex.lock();
    Session.streamShutdown(stream);
    session.write_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), sink.fins);
    try std.testing.expectEqual(@as(usize, 1), session.pending_fin_count);
    // The next maintenance round sends it, once.
    session.reapClosed(sync.monotonicMillis());
    try std.testing.expectEqual(@as(usize, 1), sink.fins);
    try std.testing.expectEqual(stream.id, sink.fin_id);
    session.reapClosed(sync.monotonicMillis());
    try std.testing.expectEqual(@as(usize, 1), sink.fins);
    Session.streamClose(stream);
}

test "shutdown, queued: writes nothing even with the writer free; the FIN goes out on the next flush" {
    const Sink = struct {
        writes: usize = 0,
        fins: usize = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            const header = try Header.decode(bytes[0..12].*);
            if (header.type == .DATA and header.flags & Flags.FIN != 0) self.fins += 1;
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const stream = try session.newStream();
    const before = sink.writes;
    // The writer is free, but a stalled link would still block a write:
    // nothing is written here.
    Session.streamShutdownQueued(stream);
    try std.testing.expectEqual(before, sink.writes);
    try std.testing.expectEqual(@as(usize, 1), session.pending_fin_count);
    session.reapClosed(sync.monotonicMillis());
    try std.testing.expectEqual(@as(usize, 1), sink.fins);
    Session.streamClose(stream);
}

test "keepalive: a ping after the idle time, dead after the limit" {
    const Sink = struct {
        pings: usize = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (bytes.len >= 12 and (try Header.decode(bytes[0..12].*)).type == .PING) self.pings += 1;
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const t0 = session.last_rx_ms.load(.monotonic);

    try std.testing.expect(session.keepAlive(t0 + 1000));
    try std.testing.expectEqual(@as(usize, 0), sink.pings);
    try std.testing.expect(session.keepAlive(t0 + keepalive_idle_ms));
    try std.testing.expectEqual(@as(usize, 1), sink.pings);
    // Not again before another idle period.
    try std.testing.expect(session.keepAlive(t0 + keepalive_idle_ms + 1000));
    try std.testing.expectEqual(@as(usize, 1), sink.pings);
    // Anything received counts as an answer.
    session.last_rx_ms.store(t0 + 30_000, .monotonic);
    try std.testing.expect(session.keepAlive(t0 + 30_000 + keepalive_dead_ms - 1));
    try std.testing.expect(!session.keepAlive(t0 + 30_000 + keepalive_dead_ms));
}

test "keepalive: the state check writes nothing (the ping is the caller's)" {
    const Sink = struct {
        writes: usize = 0,
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const t0 = session.last_rx_ms.load(.monotonic);
    const before = sink.writes;
    try std.testing.expectEqual(Session.KeepAlive.alive, session.keepAliveState(t0 + 1000));
    try std.testing.expectEqual(Session.KeepAlive.ping, session.keepAliveState(t0 + keepalive_idle_ms));
    // Marked as pinged: not asked again before another idle period.
    try std.testing.expectEqual(Session.KeepAlive.alive, session.keepAliveState(t0 + keepalive_idle_ms + 1000));
    try std.testing.expectEqual(Session.KeepAlive.dead, session.keepAliveState(t0 + keepalive_dead_ms));
    try std.testing.expectEqual(before, sink.writes);
    session.sendPing(t0 + keepalive_idle_ms);
    try std.testing.expectEqual(before + 1, sink.writes);
}

test "keepalive: every chunk of a large frame counts as received" {
    // A transport that hands out a DATA payload and nothing else.
    const Source = struct {
        left: usize,
        fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(buf.len, self.left);
            @memset(buf[0..n], 'x');
            self.left -= n;
            return n;
        }
        fn write(_: *anyopaque, bytes: []const u8) anyerror!usize {
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    const len: u32 = 200 * 1024;
    var source: Source = .{ .left = len };
    const session = try Session.init(std.testing.allocator, network.Stream.init(&source, &Source.vtable), false);
    defer session.deinit();
    const stream = try session.newStream();
    session.last_rx_ms.store(0, .monotonic);
    try session.handleData(.{ .type = .DATA, .flags = 0, .stream_id = stream.id, .length = len });
    try std.testing.expect(session.last_rx_ms.load(.monotonic) > 0);
    try std.testing.expectEqual(@as(usize, 0), source.left);
}

test "keepalive: at rest it pings and gives up later" {
    const Sink = struct {
        fn read(_: *anyopaque, _: []u8) anyerror!usize {
            return 0;
        }
        fn write(_: *anyopaque, bytes: []const u8) anyerror!usize {
            return bytes.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable: network.Stream.StreamVTable = .{ .read = read, .write = write, .close = close };
    };
    var sink: Sink = .{};
    const session = try Session.init(std.testing.allocator, network.Stream.init(&sink, &Sink.vtable), false);
    defer session.deinit();
    const t0 = session.last_rx_ms.load(.monotonic);
    session.setResting(true, t0);
    try std.testing.expectEqual(Session.KeepAlive.alive, session.keepAliveState(t0 + keepalive_dead_ms));
    try std.testing.expectEqual(Session.KeepAlive.ping, session.keepAliveState(t0 + resting_idle_ms));
    try std.testing.expectEqual(Session.KeepAlive.dead, session.keepAliveState(t0 + resting_dead_ms));
    // Back after 58 s of silence, as is normal at rest: it asks, and only no
    // answer makes the peer a dead one.
    const back = t0 + 58_000;
    session.last_ping_ms = t0;
    session.setResting(false, back);
    try std.testing.expectEqual(Session.KeepAlive.ping, session.keepAliveState(back));
    try std.testing.expectEqual(Session.KeepAlive.alive, session.keepAliveState(back + 1000));
    try std.testing.expectEqual(Session.KeepAlive.dead, session.keepAliveState(back + keepalive_dead_ms - keepalive_idle_ms));
}
