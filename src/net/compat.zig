const builtin = @import("builtin");
const std = @import("std");
const sync = @import("../sync.zig");

/// Network Address abstraction compatible with Zig 0.16.
pub const Address = struct {
    ip: std.Io.net.IpAddress,

    pub fn parseIp(s: []const u8, port: u16) !Address {
        const ip = try std.Io.net.IpAddress.parse(s, port);
        return .{ .ip = ip };
    }

    pub fn initIp4(bytes: [4]u8, port: u16) Address {
        return .{ .ip = .{ .ip4 = .{ .bytes = bytes, .port = port } } };
    }

    pub fn initIp6(bytes: [16]u8, port: u16, flow_info: u20, scope_id: u32) Address {
        return .{ .ip = .{ .ip6 = .{ .bytes = bytes, .port = port, .flow = flow_info, .interface = .{ .index = scope_id } } } };
    }

    pub fn getPort(self: Address) u16 {
        return self.ip.getPort();
    }

    pub fn setPort(self: *Address, port: u16) void {
        self.ip.setPort(port);
    }

    pub fn eql(self: Address, other: Address) bool {
        if (self.ip == .ip6 and other.ip == .ip6 and
            self.ip.ip6.interface.index != other.ip.ip6.interface.index) return false;
        return self.ip.eql(&other.ip);
    }

    /// 0.0.0.0:0 / [::]:0: no address (a relayed connection's peer).
    pub fn isUnspecified(self: Address) bool {
        if (self.getPort() != 0) return false;
        return switch (self.ip) {
            .ip4 => |ip4| std.mem.allEqual(u8, &ip4.bytes, 0),
            .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
        };
    }

    pub fn isLoopback(self: Address) bool {
        switch (self.ip) {
            .ip4 => |ip4| return ip4.bytes[0] == 127,
            .ip6 => |ip6| {
                const loopback_bytes = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
                return std.mem.eql(u8, &ip6.bytes, &loopback_bytes);
            },
        }
    }

    pub fn isPrivate(self: Address) bool {
        if (self.isLoopback()) return true;
        switch (self.ip) {
            .ip4 => |ip4| {
                const b = ip4.bytes;
                if (b[0] == 10) return true;
                if (b[0] == 172 and b[1] >= 16 and b[1] <= 31) return true;
                if (b[0] == 192 and b[1] == 168) return true;
                return false;
            },
            .ip6 => |ip6| return ip6.bytes[0] & 0xfe == 0xfc or
                (ip6.bytes[0] == 0xfe and ip6.bytes[1] & 0xc0 == 0x80),
        }
    }

    pub fn priority(self: Address) u8 {
        if (self.isPrivate()) return 10;
        return 1;
    }

    pub const PosixAddress = extern union {
        ip4: std.posix.sockaddr.in,
        ip6: std.posix.sockaddr.in6,

        pub fn len(self: *const PosixAddress) std.posix.socklen_t {
            return if (self.ip4.family == std.posix.AF.INET6)
                @sizeOf(std.posix.sockaddr.in6)
            else
                @sizeOf(std.posix.sockaddr.in);
        }
    };

    pub fn toPosix(self: Address) PosixAddress {
        return switch (self.ip) {
            .ip4 => |ip4| .{ .ip4 = .{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            } },
            .ip6 => |ip6| .{ .ip6 = .{
                .family = std.posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, ip6.port),
                .addr = ip6.bytes,
                .flowinfo = std.mem.nativeToBig(u32, ip6.flow),
                .scope_id = ip6.interface.index,
            } },
        };
    }

    pub fn fromPosix(sa: std.posix.sockaddr.in) Address {
        const port = std.mem.bigToNative(u16, sa.port);
        const bytes = @as([4]u8, @bitCast(sa.addr));
        return initIp4(bytes, port);
    }

    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        return self.ip.format(writer);
    }
};

/// Writes all of `buffer` to `stream`, anything with a `write` method; a
/// short write would desynchronize the framing.
pub fn writeFull(stream: anytype, buffer: []const u8) !void {
    var written: usize = 0;
    while (written < buffer.len) {
        const n = try stream.write(buffer[written..]);
        if (n == 0) return error.WriteZero;
        written += n;
    }
}

/// Fills `buffer` from `stream`, anything with a `read` method; fails with
/// error.EndOfStream if the stream ends first.
pub fn readFull(stream: anytype, buffer: []u8) !void {
    var total: usize = 0;
    while (total < buffer.len) {
        const n = try stream.read(buffer[total..]);
        if (n == 0) return error.EndOfStream;
        total += n;
    }
}

/// TCP / Network Stream abstraction compatible with Zig 0.16.
pub const Stream = struct {
    inner: std.Io.net.Stream,

    /// Sends small writes at once instead of holding them for the peer's
    /// ACK (Nagle). Without it a request or a frame header can wait out
    /// the peer's delayed ACK, tens of milliseconds per round trip.
    pub fn setNoDelay(self: Stream) void {
        if (builtin.os.tag == .windows) return;
        const one: c_int = 1;
        std.posix.setsockopt(self.inner.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }

    /// Whether this end's address is no longer one of this machine's (it
    /// left that network): the connection is dead, though nothing will say
    /// so for a while. Linux only; elsewhere false.
    pub fn isStranded(self: Stream) bool {
        if (builtin.os.tag != .linux) return false;
        const linux = std.os.linux;
        var addr: linux.sockaddr.storage = undefined;
        var len: linux.socklen_t = @sizeOf(@TypeOf(addr));
        if (linux.errno(linux.getsockname(@intCast(self.inner.socket.handle), @ptrCast(&addr), &len)) != .SUCCESS) return false;
        // Only an address that is here can be bound.
        switch (addr.family) {
            linux.AF.INET => @as(*linux.sockaddr.in, @ptrCast(&addr)).port = 0,
            linux.AF.INET6 => @as(*linux.sockaddr.in6, @ptrCast(&addr)).port = 0,
            else => return false,
        }
        const rc = linux.socket(addr.family, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        return linux.errno(linux.bind(fd, @ptrCast(&addr), len)) == .ADDRNOTAVAIL;
    }

    pub fn read(self: Stream, buffer: []u8) !usize {
        if (builtin.os.tag == .linux) {
            while (true) {
                const rc = std.posix.system.read(@intCast(self.inner.socket.handle), buffer.ptr, buffer.len);
                if (std.posix.errno(rc) == .INTR) continue;
                return switch (std.posix.errno(rc)) {
                    .SUCCESS => @intCast(rc),
                    .BADF => error.FileDescriptorClosed,
                    .AGAIN => error.WouldBlock,
                    .CONNRESET => error.ConnectionResetByPeer,
                    .PIPE => error.BrokenPipe,
                    else => |err| std.posix.unexpectedErrno(err),
                };
            }
        } else {
            const io = std.Io.Threaded.global_single_threaded.io();
            var bufs: [1][]u8 = .{buffer};
            return io.vtable.netRead(io.userdata, self.inner.socket.handle, &bufs);
        }
    }

    pub fn write(self: Stream, buffer: []const u8) !usize {
        if (builtin.os.tag == .linux) {
            while (true) {
                // A raw syscall: its result carries -errno, so it needs
                // linux.errno. posix.errno reads libc's errno when libc is
                // linked (Android) and would take a failure for success.
                const rc = std.os.linux.sendto(@intCast(self.inner.socket.handle), buffer.ptr, buffer.len, std.os.linux.MSG.NOSIGNAL, null, 0);
                if (std.os.linux.errno(rc) == .INTR) continue;
                return switch (std.os.linux.errno(rc)) {
                    .SUCCESS => @intCast(rc),
                    .BADF, .PIPE => error.BrokenPipe,
                    .AGAIN => error.WouldBlock,
                    .CONNRESET => error.ConnectionResetByPeer,
                    else => |err| std.posix.unexpectedErrno(err),
                };
            }
        } else {
            const io = std.Io.Threaded.global_single_threaded.io();
            var bufs: [1][]const u8 = .{buffer};
            return io.vtable.netWrite(io.userdata, self.inner.socket.handle, "", &bufs, 1);
        }
    }

    pub fn writeAll(self: Stream, buffer: []const u8) !void {
        return writeFull(self, buffer);
    }

    /// Bounds each blocking read and write to `timeout_ms`; 0 removes the
    /// bound. Expiry surfaces as error.WouldBlock. Best effort on Windows
    /// (see `winsock.setTimeouts`): a refusal there never fails the caller.
    pub fn setTimeout(self: Stream, timeout_ms: u32) !void {
        if (builtin.os.tag == .windows) return winsock.setTimeouts(self.inner.socket.handle, timeout_ms, .both);
        const tv = std.posix.timeval{
            .sec = @intCast(timeout_ms / std.time.ms_per_s),
            .usec = @intCast((timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
        };
        const fd = self.inner.socket.handle;
        try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
        try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv));
    }

    /// Bounds how long a single write may wait for room in the send buffer
    /// (0: forever); reads are left as they are. Best effort on Windows.
    pub fn setSendTimeout(self: Stream, timeout_ms: u32) !void {
        const handle = self.inner.socket.handle;
        if (builtin.os.tag == .windows) return winsock.setTimeouts(handle, timeout_ms, .send);
        const tv = std.posix.timeval{
            .sec = @intCast(timeout_ms / std.time.ms_per_s),
            .usec = @intCast((timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
        };
        try std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv));
    }

    /// Unblocks pending reads and writes without releasing the descriptor.
    /// Safe to call while another thread is blocked on this stream.
    pub fn shutdown(self: Stream) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.shutdown(io, .both) catch {};
    }

    /// Releases the descriptor. No other thread may be using the stream.
    pub fn close(self: Stream) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.shutdown();
        self.inner.close(io);
    }
};

/// TCP Server abstraction compatible with Zig 0.16.
pub const Server = struct {
    inner: std.Io.net.Server,

    pub const Connection = struct {
        stream: Stream,
        address: Address,
    };

    pub fn accept(self: *Server) !Connection {
        const io = std.Io.Threaded.global_single_threaded.io();
        const client_stream = if (builtin.os.tag == .linux) blk: {
            var sa: std.os.linux.sockaddr.storage = undefined;
            var len: std.os.linux.socklen_t = @sizeOf(@TypeOf(sa));
            const rc = while (true) {
                // Raw syscall: linux.errno, not posix.errno (see write).
                const result = std.os.linux.accept4(self.inner.socket.handle, @ptrCast(&sa), &len, std.os.linux.SOCK.CLOEXEC);
                switch (std.os.linux.errno(result)) {
                    .SUCCESS => break result,
                    .INTR => continue,
                    .BADF, .INVAL, .NOTSOCK => return error.FileDescriptorClosed,
                    .MFILE, .NFILE => return error.SystemResources,
                    .CONNABORTED => return error.ConnectionAborted,
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            };
            const addr: Address = if (sa.family == std.posix.AF.INET6) addr6: {
                const ip6: *const std.os.linux.sockaddr.in6 = @ptrCast(&sa);
                break :addr6 Address.initIp6(ip6.addr, std.mem.bigToNative(u16, ip6.port), @truncate(std.mem.bigToNative(u32, ip6.flowinfo) & 0xFFFFF), ip6.scope_id);
            } else Address.fromPosix(@as(*const std.posix.sockaddr.in, @ptrCast(&sa)).*);
            break :blk std.Io.net.Stream{ .socket = .{ .handle = @intCast(rc), .address = addr.ip } };
        } else try self.inner.accept(io);
        return .{
            .stream = .{ .inner = client_stream },
            .address = .{ .ip = client_stream.socket.address },
        };
    }

    /// Stops listening when no thread is in `accept` (a listener that never
    /// got its accept loop, or whose loop has ended). With an accept thread
    /// the order is: clear its `running`, `interrupt`, join it, `close`.
    pub fn deinit(self: *Server) void {
        self.interrupt();
        self.close();
    }

    /// Makes a blocked `accept` return without releasing the socket, so the
    /// accept thread can be joined before `close`. The loop's `running`
    /// must be cleared first. Linux: the shutdown fails the accept. Windows:
    /// closing the socket under an accept is fatal (std's AFD wait treats
    /// the cancellation as unreachable), so a connection from here wakes it
    /// and the loop, seeing `running` false, ends. Elsewhere both: a
    /// shutdown alone does not wake every system's accept.
    pub fn interrupt(self: *Server) void {
        if (builtin.os.tag != .windows) {
            _ = std.posix.system.shutdown(@intCast(self.inner.socket.handle), std.posix.SHUT.RDWR);
        }
        if (builtin.os.tag != .linux) self.wake();
    }

    /// Releases the socket. No thread may be in `accept`.
    pub fn close(self: *Server) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.inner.deinit(io);
    }

    /// Connects to this server from 127.0.0.1 and hangs up: a blocked
    /// accept returns.
    fn wake(self: *Server) void {
        const port = self.inner.socket.address.getPort();
        const stream = tcpConnectToAddress(Address.initIp4(.{ 127, 0, 0, 1 }, port)) catch return;
        stream.close();
    }
};

pub fn listen(port: u16) !Server {
    return listenOn("0.0.0.0", port);
}

/// Like listen, on 127.0.0.1 only (this device's own programs). Port 0
/// picks a free one: `server.inner.socket.address.getPort()`.
pub fn listenLoopback(port: u16) !Server {
    return listenOn("127.0.0.1", port);
}

/// A single owner for a WebDAV port. Zig's reuse_address also enables
/// SO_REUSEPORT on POSIX, which would share traffic with another listener.
/// Keep only SO_REUSEADDR so a stopped server can rebind after requests.
pub fn listenLoopbackExclusive(port: u16) !Server {
    initNetwork();
    const address = Address.initIp4(.{ 127, 0, 0, 1 }, port);
    if (builtin.os.tag == .windows) {
        const io = std.Io.Threaded.global_single_threaded.io();
        return .{ .inner = try address.ip.listen(io, .{}) };
    }
    // On Darwin std's SOCK.CLOEXEC is a stand-in for its own wrappers: the
    // kernel refuses a socket asked for with it.
    const socket_cloexec = !builtin.os.tag.isDarwin();
    const flags = std.posix.SOCK.STREAM | if (socket_cloexec) std.posix.SOCK.CLOEXEC else 0;
    const fd = std.c.socket(std.posix.AF.INET, flags, std.posix.IPPROTO.TCP);
    if (fd < 0) return error.SystemResources;
    errdefer _ = std.c.close(fd);
    if (!socket_cloexec) {
        if (std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.SystemResources;
    }
    const one: c_int = 1;
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, std.mem.asBytes(&one));
    var addr = address.toPosix();
    if (std.c.bind(fd, @ptrCast(&addr.ip4), @sizeOf(std.posix.sockaddr.in)) != 0) {
        return switch (std.posix.errno(-1)) {
            .ADDRINUSE => error.AddressInUse,
            .ADDRNOTAVAIL => error.AddressUnavailable,
            else => |err| std.posix.unexpectedErrno(err),
        };
    }
    if (std.c.listen(fd, 128) != 0) return error.SystemResources;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    if (std.c.getsockname(fd, @ptrCast(&addr.ip4), &len) != 0) return error.SystemResources;
    return .{ .inner = .{ .socket = .{ .handle = fd, .address = Address.fromPosix(addr.ip4).ip }, .options = {} } };
}

fn listenOn(ip: []const u8, port: u16) !Server {
    initNetwork();
    const io = std.Io.Threaded.global_single_threaded.io();
    const addr = try std.Io.net.IpAddress.parse(ip, port);
    const s = try addr.listen(io, .{ .reuse_address = true });
    return .{ .inner = s };
}

pub fn tcpConnectToAddress(address: Address) !Stream {
    initNetwork();
    const io = std.Io.Threaded.global_single_threaded.io();
    const s = try address.ip.connect(io, .{ .mode = .stream });
    return .{ .inner = s };
}

/// Like tcpConnectToAddress, but gives up after `timeout_ms` instead of
/// waiting out the kernel's SYN retries (minutes on Linux).
pub fn tcpConnectToAddressTimeout(address: Address, timeout_ms: u32) !Stream {
    return (try tcpConnectToAny(&.{address}, timeout_ms, 0)).stream;
}

/// Most addresses one tcpConnectToAny takes.
pub const max_connect_race = 8;

/// The connection that won a tcpConnectToAny, and which address it is to.
pub const Raced = struct { stream: Stream, index: usize };

/// Connects to whichever of a host's `addresses` answers first. They start
/// in order, each `stagger_ms` after the one before or as soon as one fails
/// (RFC 8305), so an earlier address wins when it works and a dead one costs
/// the stagger, not its whole timeout. Each gets `timeout_ms`; the losers
/// are closed. The error is the last one seen.
///
/// std.Io's connect timeout is not implemented in Zig 0.16, so Linux uses
/// non-blocking connects + poll; other targets fall back to one blocking
/// connect after another.
pub fn tcpConnectToAny(addresses: []const Address, timeout_ms: u32, stagger_ms: u32) !Raced {
    std.debug.assert(timeout_ms > 0);
    std.debug.assert(addresses.len > 0 and addresses.len <= max_connect_race);
    if (builtin.os.tag != .linux) {
        for (addresses[0 .. addresses.len - 1], 0..) |address, i| {
            return .{ .stream = tcpConnectToAddress(address) catch continue, .index = i };
        }
        return .{ .stream = try tcpConnectToAddress(addresses[addresses.len - 1]), .index = addresses.len - 1 };
    }

    const linux = std.os.linux;
    // One slot per started address; -1 once it failed (poll skips those).
    var fds: [max_connect_race]linux.pollfd = undefined;
    var deadlines: [max_connect_race]i64 = undefined;
    var started: usize = 0;
    var open: usize = 0;
    defer for (fds[0..started]) |f| if (f.fd >= 0) {
        _ = linux.close(f.fd);
    };
    var next_at = sync.monotonicMillis();
    var last_err: anyerror = error.ConnectionTimedOut;
    while (true) {
        const now = sync.monotonicMillis();
        for (fds[0..started], deadlines[0..started]) |*f, deadline| {
            if (f.fd < 0 or now < deadline) continue;
            _ = linux.close(f.fd);
            f.fd = -1;
            open -= 1;
            last_err = error.ConnectionTimedOut;
        }
        if (started < addresses.len and (open == 0 or now >= next_at)) {
            next_at = now + stagger_ms;
            fds[started] = .{ .fd = -1, .events = linux.POLL.OUT, .revents = 0 };
            deadlines[started] = now + timeout_ms;
            if (startConnect(addresses[started])) |fd| {
                fds[started].fd = fd;
                open += 1;
            } else |err| {
                last_err = err;
                next_at = now;
            }
            started += 1;
            continue;
        }
        if (open == 0) return last_err;

        var wake = if (started < addresses.len) next_at else std.math.maxInt(i64);
        for (fds[0..started], deadlines[0..started]) |f, deadline| {
            if (f.fd >= 0) wake = @min(wake, deadline);
        }
        const wait_ms = @max(wake - now, 0);
        // Android's seccomp profile forbids the raw `poll` syscall (bionic
        // only uses ppoll), so wait on ppoll even on desktop Linux.
        var timeout: linux.timespec = .{
            .sec = @intCast(@divTrunc(wait_ms, std.time.ms_per_s)),
            .nsec = @intCast(@rem(wait_ms, std.time.ms_per_s) * std.time.ns_per_ms),
        };
        switch (linux.errno(linux.ppoll(&fds, @intCast(started), &timeout, null))) {
            .SUCCESS => {},
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        for (fds[0..started], 0..) |*f, i| {
            if (f.fd < 0 or f.revents == 0) continue;
            if (finishConnect(f.fd)) {
                const fd = f.fd;
                f.fd = -1; // the caller's now
                return .{ .stream = .{ .inner = .{ .socket = .{ .handle = fd, .address = addresses[i].ip } } }, .index = i };
            } else |err| {
                _ = linux.close(f.fd);
                f.fd = -1;
                open -= 1;
                last_err = err;
                next_at = now;
            }
        }
    }
}

/// A non-blocking socket connecting to `address` (Linux). Caller closes it.
fn startConnect(address: Address) !i32 {
    const linux = std.os.linux;
    const family: u32 = switch (address.ip) {
        .ip4 => linux.AF.INET,
        .ip6 => linux.AF.INET6,
    };
    const sock_rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    switch (linux.errno(sock_rc)) {
        .SUCCESS => {},
        .MFILE, .NFILE => return error.SystemResources,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    const fd: i32 = @intCast(sock_rc);
    errdefer _ = linux.close(fd);

    var sa4: linux.sockaddr.in = undefined;
    var sa6: linux.sockaddr.in6 = undefined;
    const sa_ptr: *const linux.sockaddr, const sa_len: linux.socklen_t = switch (address.ip) {
        .ip4 => |ip4| blk: {
            sa4 = .{ .port = std.mem.nativeToBig(u16, ip4.port), .addr = @bitCast(ip4.bytes) };
            break :blk .{ @ptrCast(&sa4), @sizeOf(linux.sockaddr.in) };
        },
        .ip6 => |ip6| blk: {
            sa6 = .{ .port = std.mem.nativeToBig(u16, ip6.port), .flowinfo = std.mem.nativeToBig(u32, ip6.flow), .addr = ip6.bytes, .scope_id = ip6.interface.index };
            break :blk .{ @ptrCast(&sa6), @sizeOf(linux.sockaddr.in6) };
        },
    };
    // Connected at once or not, the socket polls writable when it is.
    switch (linux.errno(linux.connect(fd, sa_ptr, sa_len))) {
        .SUCCESS, .INPROGRESS => return fd,
        else => |err| return connectErrno(err),
    }
}

/// What a socket from startConnect came to, once it polls ready. Connected:
/// back to blocking mode, as the rest of the stack uses it.
fn finishConnect(fd: i32) !void {
    const linux = std.os.linux;
    var so_error: i32 = 0;
    var len: linux.socklen_t = @sizeOf(i32);
    switch (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&so_error), &len))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    if (so_error != 0) return connectErrno(@enumFromInt(so_error));
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    _ = linux.fcntl(fd, linux.F.SETFL, flags & ~nonblock);
}

fn connectErrno(err: std.os.linux.E) anyerror {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .TIMEDOUT => error.ConnectionTimedOut,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        else => std.posix.unexpectedErrno(err),
    };
}

test "IPv6 POSIX conversion preserves scope and private ranges" {
    const address = Address.initIp6(.{ 0xfe, 0x80 } ++ .{0} ** 14, 1234, 42, 7);
    try std.testing.expect(address.isPrivate());
    try std.testing.expect((try Address.parseIp("fc00::1", 1)).isPrivate());
    try std.testing.expect((try Address.parseIp("fd00::1", 1)).isPrivate());
    try std.testing.expect(!(try Address.parseIp("2001:db8::1", 1)).isPrivate());
    const sa = address.toPosix();
    try std.testing.expectEqual(@as(u32, 7), sa.ip6.scope_id);
    try std.testing.expectEqual(@as(u32, 42), std.mem.bigToNative(u32, sa.ip6.flowinfo));
    try std.testing.expectEqual(@as(u16, 1234), std.mem.bigToNative(u16, sa.ip6.port));
    try std.testing.expectEqual(@as(std.posix.socklen_t, @sizeOf(std.posix.sockaddr.in6)), sa.len());
}

test "bad socket descriptor is an error rather than EOF" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const stream = Stream{ .inner = .{ .socket = .{ .handle = -1, .address = Address.initIp4(.{ 0, 0, 0, 0 }, 0).ip } } };
    var byte: [1]u8 = undefined;
    try std.testing.expectError(error.FileDescriptorClosed, stream.read(&byte));
}

/// Starts Winsock (2.2) once per process; a no-op elsewhere and on later
/// calls. std opens its sockets straight on the AFD driver and never calls
/// WSAStartup, which every ws2_32 call (the socket timeouts here) needs.
/// Called wherever a socket is made; safe from any thread.
pub fn initNetwork() void {
    if (builtin.os.tag != .windows) return;
    winsock.start();
}

const winsock = struct {
    const Handle = @TypeOf(@as(std.Io.net.Socket, undefined).handle);
    const Which = enum { both, send };

    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: Handle, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;

    /// 0: not started, 1: started, 2: refused (not retried).
    var state: std.atomic.Value(u8) = .init(0);
    var warned: std.atomic.Value(bool) = .init(false);

    fn start() void {
        if (state.load(.acquire) != 0) return;
        // WSADATA is at most 408 bytes; Winsock only writes to it. Two
        // threads racing here both start it, which Winsock counts and allows.
        var data: [512]u8 align(16) = undefined;
        const rc = WSAStartup(0x0202, &data);
        state.store(if (rc == 0) 1 else 2, .release);
        if (rc != 0) std.debug.print("network: WSAStartup failed ({d}); socket timeouts are off\n", .{rc});
    }

    /// Winsock takes a DWORD of milliseconds (0: none, as elsewhere). The
    /// handle is std's AFD socket, the kernel object a SOCKET names; when
    /// Winsock still refuses it the connection goes on without the bound
    /// (the handshake deadline and keepalive still end a dead one), said
    /// once with the Winsock error.
    fn setTimeouts(handle: Handle, timeout_ms: u32, which: Which) void {
        start();
        const ws = std.os.windows.ws2_32;
        const ms: u32 = timeout_ms;
        var failed = false;
        if (which == .both) failed = setsockopt(handle, ws.SOL.SOCKET, ws.SO.RCVTIMEO, std.mem.asBytes(&ms), @sizeOf(u32)) != 0;
        if (!failed) failed = setsockopt(handle, ws.SOL.SOCKET, ws.SO.SNDTIMEO, std.mem.asBytes(&ms), @sizeOf(u32)) != 0;
        if (!failed or warned.swap(true, .acq_rel)) return;
        std.debug.print("network: can't set socket timeouts (Winsock error {d}); carrying on without them\n", .{WSAGetLastError()});
    }
};

test "initNetwork can be called any number of times" {
    initNetwork();
    initNetwork();
}

test "interrupt ends a blocked accept before the listener closes" {
    const Loop = struct {
        server: Server,
        running: std.atomic.Value(bool) = .init(true),
        ended: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.ended.store(true, .release);
            while (self.running.load(.acquire)) {
                const conn = self.server.accept() catch {
                    if (!self.running.load(.acquire)) return;
                    continue;
                };
                conn.stream.close();
            }
        }
    };
    var loop: Loop = .{ .server = try listenLoopback(0) };
    const port = loop.server.inner.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, Loop.run, .{&loop});

    // The listener serves, and keeps serving after a first connection.
    (try tcpConnectToAddress(Address.initIp4(.{ 127, 0, 0, 1 }, port))).close();

    loop.running.store(false, .release);
    loop.server.interrupt();
    thread.join();
    // Joined with the socket still open: nothing was closed under accept.
    try std.testing.expect(loop.ended.load(.acquire));
    loop.server.close();
    // Zig 0.16 has no name for a refused connection on Windows.
    const refused = if (builtin.os.tag == .windows) error.Unexpected else error.ConnectionRefused;
    try std.testing.expectError(refused, tcpConnectToAddress(Address.initIp4(.{ 127, 0, 0, 1 }, port)));
}
