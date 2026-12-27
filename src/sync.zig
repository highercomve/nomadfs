const std = @import("std");
const builtin = @import("builtin");

/// Thread-safe Mutex compatible with Zig 0.16 std.Io infrastructure.
pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        std.Io.Threaded.mutexLock(&self.inner);
    }

    pub fn unlock(self: *Mutex) void {
        std.Io.Threaded.mutexUnlock(&self.inner);
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }
};

/// Condition variable built on a futex sequence counter, so that it can
/// offer a timed wait (std.Io.Condition has none in Zig 0.16).
/// Waiters must re-check their predicate after waking (spurious wakeups).
pub const Condition = struct {
    seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Caller holds `mutex`.
    pub fn wait(self: *Condition, mutex: *Mutex) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const observed = self.seq.load(.acquire);
        mutex.unlock();
        io.futexWaitUncancelable(u32, &self.seq.raw, observed);
        mutex.lock();
    }

    /// Like wait, but also returns once `timeout_ns` has elapsed.
    /// Caller holds `mutex`.
    pub fn timedWait(self: *Condition, mutex: *Mutex, timeout_ns: u64) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const observed = self.seq.load(.acquire);
        mutex.unlock();
        io.futexWaitTimeout(u32, &self.seq.raw, observed, .{ .duration = .{
            .raw = .fromNanoseconds(@intCast(timeout_ns)),
            .clock = .awake,
        } }) catch {};
        mutex.lock();
    }

    pub fn signal(self: *Condition) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        _ = self.seq.fetchAdd(1, .release);
        io.futexWake(u32, &self.seq.raw, 1);
    }

    pub fn broadcast(self: *Condition) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        _ = self.seq.fetchAdd(1, .release);
        io.futexWake(u32, &self.seq.raw, std.math.maxInt(u32));
    }
};

/// Reader-writer lock compatible with Zig 0.16.
pub const RwLock = struct {
    inner: std.Io.RwLock = .init,

    pub fn lock(self: *RwLock) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.lockUncancelable(io);
    }

    pub fn unlock(self: *RwLock) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.unlock(io);
    }

    pub fn lockShared(self: *RwLock) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.lockSharedUncancelable(io);
    }

    pub fn unlockShared(self: *RwLock) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.unlockShared(io);
    }
};

/// WaitGroup compatible with Zig 0.16. Supports any number of waiters and
/// reuse after reaching zero.
pub const WaitGroup = struct {
    mutex: Mutex = .{},
    cond: Condition = .{},
    pending: usize = 0,

    pub fn start(wg: *WaitGroup) void {
        wg.mutex.lock();
        defer wg.mutex.unlock();
        wg.pending += 1;
    }

    pub fn wait(wg: *WaitGroup) void {
        wg.mutex.lock();
        defer wg.mutex.unlock();
        while (wg.pending > 0) wg.cond.wait(&wg.mutex);
    }

    pub fn finish(wg: *WaitGroup) void {
        wg.mutex.lock();
        defer wg.mutex.unlock();
        std.debug.assert(wg.pending > 0);
        wg.pending -= 1;
        if (wg.pending == 0) wg.cond.broadcast();
    }
};

/// Sleeps for specified nanoseconds without requiring libc.
pub fn sleep(nanoseconds: u64) void {
    if (builtin.os.tag == .linux) {
        const ts: std.os.linux.timespec = .{
            .sec = @intCast(nanoseconds / std.time.ns_per_s),
            .nsec = @intCast(nanoseconds % std.time.ns_per_s),
        };
        _ = std.os.linux.nanosleep(&ts, null);
    } else {
        const io = std.Io.Threaded.global_single_threaded.io();
        const duration: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = @intCast(nanoseconds) },
            .clock = .awake,
        };
        _ = duration.sleep(io) catch {};
    }
}

/// A sleep that ends early when something happens, so that a background
/// thread needs no timer of its own to notice it: a phone's processor only
/// rests between timers.
pub const Alarm = struct {
    mutex: Mutex = .{},
    cond: Condition = .{},
    rung: bool = false,

    /// Sleeps `ns`, or until ring(). One rung since the last wait ends this
    /// one at once.
    pub fn wait(self: *Alarm, ns: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const until = monotonicMillis() + @as(i64, @intCast(@min(ns / std.time.ns_per_ms, std.math.maxInt(u32))));
        while (!self.rung) {
            const left = until - monotonicMillis();
            if (left <= 0) return;
            self.cond.timedWait(&self.mutex, @as(u64, @intCast(left)) * std.time.ns_per_ms);
        }
        self.rung = false;
    }

    pub fn ring(self: *Alarm) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.rung = true;
        self.cond.broadcast();
    }
};

test "an alarm wakes its sleeper at once, also when rung before" {
    var alarm: Alarm = .{};
    alarm.ring();
    var began = monotonicMillis();
    alarm.wait(5 * std.time.ns_per_s);
    const Ringer = struct {
        fn run(a: *Alarm) void {
            sleep(50 * std.time.ns_per_ms);
            a.ring();
        }
    };
    const t = try std.Thread.spawn(.{}, Ringer.run, .{&alarm});
    alarm.wait(5 * std.time.ns_per_s);
    t.join();
    try std.testing.expect(monotonicMillis() - began < 2000);
    began = monotonicMillis();
    alarm.wait(60 * std.time.ns_per_ms); // not rung: the whole time
    try std.testing.expect(monotonicMillis() - began >= 59);
}

/// One background thread: start() runs `func(args)` once (again after a
/// stop), stop() asks it to end (its loop watches `running`) and joins it.
/// Both are idempotent.
pub const Worker = struct {
    running: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    alarm: Alarm = .{},

    pub fn start(self: *Worker, comptime func: anytype, args: anytype) !void {
        if (self.running.swap(true, .acq_rel)) return;
        self.thread = std.Thread.spawn(.{}, func, args) catch |err| {
            self.running.store(false, .release);
            return err;
        };
    }

    pub fn stop(self: *Worker) void {
        if (!self.running.swap(false, .acq_rel)) return;
        self.alarm.ring();
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn isRunning(self: *const Worker) bool {
        return self.running.load(.acquire);
    }

    /// For the thread's loop: sleeps `ns`, or until wake() or stop().
    /// Returns whether to go on.
    pub fn wait(self: *Worker, ns: u64) bool {
        if (self.isRunning()) self.alarm.wait(ns);
        return self.isRunning();
    }

    pub fn wake(self: *Worker) void {
        self.alarm.ring();
    }
};

/// Runs `func(ctx, i)` for every `i` below `count`, up to `max_threads` at
/// once (the calling thread is one of them), and returns when all are done.
/// Threads that can't be started only make it slower.
pub fn parallelFor(comptime max_threads: usize, count: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize) void) void {
    comptime std.debug.assert(max_threads > 0);
    const Shared = struct {
        ctx: @TypeOf(ctx),
        count: usize,
        next: std.atomic.Value(usize) = .init(0),

        fn work(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.count) return;
                func(self.ctx, i);
            }
        }
    };
    var shared = Shared{ .ctx = ctx, .count = count };
    var threads: [max_threads]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    while (started + 1 < @min(count, max_threads)) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Shared.work, .{&shared}) catch break;
    }
    shared.work();
}

test "parallelFor runs every index once, several at a time" {
    const Ctx = struct {
        hits: [40]std.atomic.Value(u32) = @splat(.init(0)),
        fn run(self: *@This(), i: usize) void {
            _ = self.hits[i].fetchAdd(1, .monotonic);
            sleep(20 * std.time.ns_per_ms);
        }
    };
    var ctx: Ctx = .{};
    const before = monotonicMillis();
    parallelFor(8, ctx.hits.len, &ctx, Ctx.run);
    // One after another it takes 800 ms.
    try std.testing.expect(monotonicMillis() - before < 600);
    for (&ctx.hits) |*h| try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
    parallelFor(8, 0, &ctx, Ctx.run);
}

/// Unix time in seconds; 0 for a clock set before 1970 (never panics).
pub fn nowSeconds() u64 {
    return std.math.cast(u64, timestamp()) orelse 0;
}

/// Returns current Unix timestamp in seconds.
pub fn timestamp() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Clock.real.now(io).toSeconds();
}

/// Milliseconds on a clock that never jumps; use for deadlines.
pub fn monotonicMillis() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}

/// Returns current Unix timestamp in milliseconds.
pub fn milliTimestamp() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Clock.real.now(io).toMilliseconds();
}

test "sync primitives work correctly" {
    var m: Mutex = .{};
    var c: Condition = .{};
    var wg: WaitGroup = .{};
    var rw: RwLock = .{};

    rw.lock();
    rw.unlock();
    rw.lockShared();
    rw.unlockShared();

    try std.testing.expect(timestamp() > 1700000000);
    try std.testing.expect(milliTimestamp() > 1700000000000);

    var signalled = false;
    m.lock();
    errdefer m.unlock();
    wg.start();
    const t = try std.Thread.spawn(.{}, struct {
        fn run(mutex: *Mutex, cond: *Condition, group: *WaitGroup, ready: *bool) void {
            mutex.lock();
            ready.* = true;
            cond.signal();
            mutex.unlock();
            group.finish();
        }
    }.run, .{ &m, &c, &wg, &signalled });
    t.detach();

    while (!signalled) c.wait(&m);
    m.unlock();

    wg.wait();
}

test "WaitGroup supports reuse and concurrent waiters" {
    var wg: WaitGroup = .{};
    wg.wait(); // Nothing pending: returns immediately.

    var round: usize = 0;
    while (round < 2) : (round += 1) {
        wg.start();
        wg.start();
        const Waiter = struct {
            fn run(group: *WaitGroup) void {
                group.wait();
            }
        };
        const w1 = try std.Thread.spawn(.{}, Waiter.run, .{&wg});
        const w2 = try std.Thread.spawn(.{}, Waiter.run, .{&wg});
        wg.finish();
        wg.finish();
        w1.join();
        w2.join();
        try std.testing.expectEqual(@as(usize, 0), wg.pending);
    }
}

test "Condition.timedWait returns after the timeout" {
    var m: Mutex = .{};
    var c: Condition = .{};
    m.lock();
    defer m.unlock();
    const start = monotonicMillis();
    c.timedWait(&m, 50 * std.time.ns_per_ms);
    try std.testing.expect(monotonicMillis() - start >= 40);
}
