//! NomadFS commands for the Oriel page.
//!
//! One global node handle backs every command: the app runs at most one
//! node per process. Each command parses the page's arguments, calls the
//! core service for the feature (settings, membership, Node's file and
//! backup services, fs.remote), and shapes the answer for the page; the
//! node itself is created through the C ABI in `src/mobile/api.zig`, as
//! on the phones.

const std = @import("std");
const builtin = @import("builtin");
const nomadfs = @import("nomadfs");

const mobile = nomadfs.mobile_api;
const Ticket = nomadfs.device.pairing.Ticket;
const TrustStore = nomadfs.device.trust.Store;
const Identity = nomadfs.device.identity.Identity;
const DevicePaths = nomadfs.device.paths.Paths;
const config_mod = nomadfs.config;
const NodeID = nomadfs.net.id.NodeID;
const Membership = nomadfs.device.membership.Membership;

/// Matches HOME's `.nomadfs`, like the CLI's default lookup.
pub const default_config_subpath = ".nomadfs/nomadfs.conf";

/// Bounded text payloads; the core stores files, not unbounded strings.
pub const max_text_len: usize = 8 * 1024 * 1024;

var g_node: ?*mobile.NodeHandle = null;
/// Resolved once; staging files go here instead of /tmp (which does not
/// exist on Android).
var g_tmp_dir: ?[]const u8 = null;
/// Staging dir for the tmp file `nomadfs_put_file` reads: /tmp on
/// desktop, the Oriel-provided cache dir on Android. Callers already
/// hold `g_mutex`.
fn initTmpDir() void {
    if (g_tmp_dir != null) return;
    if (builtin.abi.isAndroid() and g_android_data_dir != null) {
        g_tmp_dir = std.fmt.allocPrint(std.heap.page_allocator, "{s}/cache\x00", .{g_android_data_dir.?}) catch null;
        if (g_tmp_dir) |d| g_tmp_dir = d[0 .. d.len - 1 :0];
        if (g_tmp_dir) |dir| {
            const io = std.Io.Threaded.global_single_threaded.io();
            std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        }
    } else if (builtin.os.tag == .windows) {
        // %TEMP% (the user's AppData\Local\Temp); there is no /tmp.
        const temp = nomadfs.env.getEnv(std.heap.page_allocator, "TEMP") orelse return;
        g_tmp_dir = std.heap.page_allocator.dupeZ(u8, temp) catch null;
    } else {
        g_tmp_dir = std.heap.page_allocator.dupeZ(u8, "/tmp") catch null;
    }
}
var g_mutex: nomadfs.sync.Mutex = .{};
/// Serialises every read-modify-write of the config file: the core editor
/// (config_file.zig) and ensureConfig share its lock. Lock order: g_mutex
/// first, then this one. Nothing takes g_mutex while holding it, and
/// nothing holding it calls config_file.edit.
const g_config_mutex = &nomadfs.config_file.mutex;
var g_tick: u64 = 0;

/// Owner-only, like `device.key` and `trust.store`: the config holds the
/// swarm key, and the directory holds the keys. Windows keeps its defaults.
const config_file = nomadfs.config_file;
const private_file_perms = config_file.private_file_perms;
const private_dir_perms = config_file.private_dir_perms;

pub const NodeOpenArgs = struct { config_path: []const u8 };
pub const DeviceEntry = struct {
    fingerprint: []const u8,
    label: []const u8,
    added_at: u64,
};

pub fn isRunning() bool {
    g_mutex.lock();
    defer g_mutex.unlock();
    return g_node != null;
}

/// `invoke("node_open", { config_path })`: opens and starts listening.
/// Why the node didn't start: another node (a `nomadfs` service, a mount)
/// already runs on this config, or the config is wrong.
fn whyNotStarted(gpa: std.mem.Allocator, config_path: []const u8) anyerror {
    var config = config_mod.parseConfig(gpa, config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    const lock = nomadfs.device.paths.lockNode(gpa, config.node.key_path) catch |err| return err;
    lock.close(std.Io.Threaded.global_single_threaded.io());
    return error.ConfigInvalid;
}

pub fn nodeOpen(gpa: std.mem.Allocator, args: NodeOpenArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    if (g_node != null) return;

    const path = try gpa.dupeZ(u8, args.config_path);
    defer gpa.free(path);

    const node = mobile.nomadfs_node_new(path.ptr) orelse return whyNotStarted(gpa, args.config_path);
    // A trusted device may rotate the swarm key: adopt it.
    g_rotation.watch(&node.node, args.config_path) catch |err|
        std.debug.print("rotation: not watching: {any}\n", .{err});
    if (mobile.nomadfs_node_run(node) != 0) {
        mobile.nomadfs_node_free(node);
        return error.NodeFailedToStart;
    }
    g_node = node;
    g_adds.allow();
    // A page's batch begun on an earlier node never lands on this one.
    _ = g_node_session.fetchAdd(1, .acq_rel);
    if (after_node_open) |wire| wire(node);
    if (g_resting.load(.acquire)) node.node.setResting(true);

    // Reach the devices this one joined (config bootstrap_peers), and keep
    // finding devices: the same thread re-dials remembered ones and looks
    // for new ones, so it runs even with no bootstrap peers.
    const csv = try std.mem.joinZ(gpa, ",", node.config.network.bootstrap_peers);
    defer gpa.free(csv);
    _ = mobile.nomadfs_node_bootstrap(node, csv.ptr);
}

/// `invoke("node_close")`.
/// Media reads in progress (media.zig). They read through the node without
/// holding g_mutex, so a slow fetch doesn't stall every other command;
/// nodeClose waits for them before freeing the node.
var g_media_users: std.atomic.Value(u32) = .init(0);

/// The running node for one media read, or null; pair with mediaRelease.
pub fn mediaAcquire() ?*mobile.NodeHandle {
    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return null;
    _ = g_media_users.fetchAdd(1, .acq_rel);
    return handle;
}

/// Stops what reads through the node for long (downloads), set by main.
pub var before_node_close: ?*const fn () void = null;

/// Runs with g_mutex held right after the node started, however it was
/// opened (node_open, joining with an invite, a restart, a key rotation):
/// whatever the page listens to on the node is wired here. Set by main.
pub var after_node_open: ?*const fn (node: *mobile.NodeHandle) void = null;

/// The app is in the background (background.zig).
var g_resting: std.atomic.Value(bool) = .init(false);
/// Held to tell the node: of two changes in a row, the later one stays.
var g_resting_mutex: nomadfs.sync.Mutex = .{};

/// Tells the running node, and the next one opened. From the UI thread, which
/// must not wait for the lock a starting node holds.
pub fn setResting(on: bool) void {
    g_resting.store(on, .release);
    const Tell = struct {
        fn run() void {
            const handle = mediaAcquire() orelse return;
            defer mediaRelease();
            g_resting_mutex.lock();
            defer g_resting_mutex.unlock();
            handle.node.setResting(g_resting.load(.acquire));
        }
    };
    const t = std.Thread.spawn(.{}, Tell.run, .{}) catch return;
    t.detach();
}

pub fn mediaRelease() void {
    _ = g_media_users.fetchSub(1, .acq_rel);
}

pub fn nodeClose() void {
    // Before the lock: a copy waiting to pin the node needs it to stop.
    if (before_node_close) |stop| stop();
    // After the unlock below (defers run last first): unmounting can take seconds.
    var webdav: ?*nomadfs.webdav_mount.Mount = null;
    defer if (webdav) |m| m.stop();
    g_mutex.lock();
    defer g_mutex.unlock();
    webdav = stopMountLocked(); // the mount reads through this node
    // No new media reads can start (they need g_mutex); let current ones end.
    while (g_media_users.load(.acquire) > 0) nomadfs.sync.sleep(10 * std.time.ns_per_ms);
    // Freeing the node drops its uploads and their pieces: the page starts over.
    _ = g_node_session.fetchAdd(1, .acq_rel);
    if (g_node) |node| {
        mobile.nomadfs_node_free(node);
        g_node = null;
    }
}

/// Callers already hold `g_mutex`; this must not lock again.
fn nextTickPath(buf: []u8, comptime suffix: []const u8) ![:0]u8 {
    initTmpDir();
    const base = g_tmp_dir orelse return error.NoTempDir;
    g_tick += 1;
    return std.fmt.bufPrintZ(buf, "{s}/nomadfs-gui-{d}{s}", .{ base, g_tick, suffix });
}

/// The absolute CLI-shaped default: `$HOME/.nomadfs/nomadfs.conf`.
/// Where per-device files live: `$HOME` on desktop (same layout the CLI
/// uses), the Oriel app data dir on Android (no HOME env there).
/// Set by the app shell (main.zig) at startup on Android, where there is
/// no $HOME: Oriel hands over the app's private data dir.
var g_android_data_dir: ?[]const u8 = null;

/// The host data dir Oriel provides; caller keeps it for the process
/// lifetime (it leaks one allocation by design).
pub fn initAndroidDataDir(dir: []const u8) void {
    if (g_android_data_dir == null) {
        g_android_data_dir = std.heap.page_allocator.dupe(u8, dir) catch null;
    }
}

pub fn dataDir(gpa: std.mem.Allocator) ![]const u8 {
    if (builtin.abi.isAndroid() and g_android_data_dir != null)
        return gpa.dupe(u8, g_android_data_dir.?);
    const home_env = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = nomadfs.env.getEnv(gpa, home_env) orelse return error.HomeNotFound;
    defer gpa.free(home);
    return std.fs.path.join(gpa, &.{ home, ".nomadfs" });
}

pub fn defaultConfigPath(gpa: std.mem.Allocator) ![]const u8 {
    const dir = try dataDir(gpa);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, "nomadfs.conf" });
}

/// `invoke("node_state")`.
pub fn nodeState(gpa: std.mem.Allocator) !NodeStateResult {
    g_mutex.lock();
    defer g_mutex.unlock();
    var device_id: []const u8 = "";
    if (g_node) |node| {
        var buf: [65]u8 = undefined;
        if (mobile.nomadfs_node_device_id(node, &buf, buf.len) == 0) {
            device_id = try gpa.dupe(u8, buf[0..64]);
        }
    }
    return .{ .running = g_node != null, .device_id = device_id, .session = g_node_session.load(.acquire) };
}

pub const ConfigResult = struct { path: []const u8, created: bool };

pub const PairTicketResult = struct { uri: []const u8, fingerprint: []const u8, nickname: []const u8 };
/// `session` changes whenever the node opens or closes: the page drops
/// work begun on an earlier node even when `running` stays true.
pub const NodeStateResult = struct { running: bool, device_id: []const u8, session: u64 };
pub const PutTextArgs = struct { text: []const u8 };
pub const GetTextArgs = struct { cid: []const u8 };
pub const TrustDeviceArgs = struct { config_path: []const u8, uri: []const u8 };
pub const ListArgs = struct { config_path: []const u8 };
pub const PairTicketArgs = struct { config_path: []const u8, address: []const u8 };
pub const RevokeDeviceArgs = struct { config_path: []const u8, query: []const u8 };

/// Writes a CLI-shaped config the first time, returns the path and whether
/// the file was newly created. The swarm key is random, like `--pair`'s
/// transport key; it lands in the user's own configuration file.
pub fn ensureConfig(gpa: std.mem.Allocator) !ConfigResult {
    const path = try defaultConfigPath(gpa);
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = try dataDir(gpa);
    defer gpa.free(dir);

    g_config_mutex.lock();
    defer g_config_mutex.unlock();
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        try createConfig(gpa, io, dir, path);
        return .{ .path = path, .created = true };
    };
    // A config written before owner-only modes existed holds the swarm key
    // world-readable: tighten it and its directory. Best effort, and not on
    // Windows: it has no mode bits (the profile's ACLs keep the file
    // private), and changing attributes needs a writable handle, so a
    // read-only open failed with AccessDenied and took every page that
    // needs the config down with it.
    if (builtin.os.tag == .windows) return .{ .path = path, .created = false };
    if (std.Io.Dir.cwd().openFile(io, path, .{})) |file_val| {
        var file = file_val;
        defer file.close(io);
        file.setPermissions(io, private_file_perms) catch {};
    } else |_| {}
    // `.iterate`: a real descriptor (the default is O_PATH, which fchmod
    // refuses with EBADF).
    if (std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true })) |d_val| {
        var d = d_val;
        defer d.close(io);
        d.setPermissions(io, private_dir_perms) catch {};
    } else |_| {}
    return .{ .path = path, .created = false };
}

/// Writes a new config with a random swarm key, in `dir` (created owner-only
/// with its keys subdirectory). Caller holds g_config_mutex.
fn createConfig(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, path: []const u8) !void {
    const keys_path = try std.fs.path.join(gpa, &.{ dir, "keys", "node.key" });
    defer gpa.free(keys_path);
    const storage_path_abs = try std.fs.path.join(gpa, &.{ dir, "data" });
    defer gpa.free(storage_path_abs);

    var swarm: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &swarm);
    // The swarm key admits devices to the swarm: from the OS's secure
    // random source, never a seeded PRNG.
    var rnd: [32]u8 = undefined;
    try io.randomSecure(&rnd);
    defer std.crypto.secureZero(u8, &rnd);
    const swarm_key = std.fmt.bufPrint(&swarm, "{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch unreachable;

    _ = try std.Io.Dir.cwd().createDirPathStatus(io, std.fs.path.dirname(path) orelse "/", private_dir_perms);
    const keys_dir = try std.fs.path.join(gpa, &.{ dir, "keys" });
    defer gpa.free(keys_dir);
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, keys_dir, private_dir_perms);

    var text: std.Io.Writer.Allocating = .init(gpa);
    defer {
        @memset(text.written(), 0);
        text.deinit();
    }
    var nick_buf: [64]u8 = undefined;
    try text.writer.print("\n[node]\nnickname = \"{s}\"\nswarm_key = \"{s}\"\nkey_path = \"{s}\"\n" ++
        "\n[storage]\nenabled = true\nstorage_path = \"{s}\"\n" ++
        "\n[network]\nport = 14700\ntransport = \"tcp\"\nupnp_enabled = false\n" ++
        "enable_mdns = false\nwrite_quorum = 0\n" ++
        // Phones keep only their own files unless the user says otherwise.
        (if (builtin.abi.isAndroid()) "accept_copies = false\n" else ""), .{ defaultNickname(&nick_buf), swarm_key, keys_path, storage_path_abs });
    try config_file.writeAtomic(gpa, io, path, text.written());
}

/// What other devices call this one until it is renamed: the hostname on
/// desktop Linux. Android starts as "gui" and the page renames it after the
/// phone model on first run.
fn defaultNickname(buf: *[64]u8) []const u8 {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return "gui";
    const io = std.Io.Threaded.global_single_threaded.io();
    var file = std.Io.Dir.cwd().openFile(io, "/etc/hostname", .{}) catch return "Desktop";
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return "Desktop";
    const name = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "\"\n") != null) return "Desktop";
    return name;
}

/// `invoke("put_text", { text })`: stores the text and returns its CID.
pub fn putText(gpa: std.mem.Allocator, args: PutTextArgs) ![]const u8 {
    if (args.text.len == 0 or args.text.len > max_text_len) return error.InvalidArgument;

    g_mutex.lock();
    defer g_mutex.unlock();
    const node = g_node orelse return error.NotRunning;

    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [64]u8 = undefined;
    const tmp_path = try nextTickPath(&buf, ".bin");
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer file.close(io);
        try file.writePositionalAll(io, args.text, 0);
    }

    const cid_ptr = mobile.nomadfs_put_file(node, tmp_path.ptr) orelse return error.PutFailed;
    defer mobile.nomadfs_free(cid_ptr);
    const cid = std.mem.span(cid_ptr);
    return gpa.dupe(u8, cid[0..64]);
}

/// `invoke("get_text", { cid })`: reassembles the file and returns text.
pub fn getText(gpa: std.mem.Allocator, args: GetTextArgs) ![]const u8 {
    if (args.cid.len != 64) return error.InvalidArgument;

    // Pinned, not g_mutex held, while it fetches.
    const node = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();

    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [64]u8 = undefined;
    const out_path = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        break :blk try nextTickPath(&buf, "-out.bin");
    };
    defer std.Io.Dir.cwd().deleteFile(io, out_path) catch {};

    const cid_z = try gpa.dupeZ(u8, args.cid);
    defer gpa.free(cid_z);
    if (mobile.nomadfs_get_file(node, cid_z.ptr, out_path.ptr) != 0) return error.GetFailed;

    var file = try std.Io.Dir.cwd().openFile(io, out_path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > max_text_len) return error.FileTooLarge;
    const body = try gpa.alloc(u8, @intCast(size));
    _ = try file.readPositionalAll(io, body, 0);
    return body;
}

/// `invoke("pair_ticket", { config_path, address })`: prints the ticket URL
/// the CLI's --pair would print (no QR in a webview; the page can render
/// it from the URI).
pub fn pairTicket(gpa: std.mem.Allocator, args: PairTicketArgs) !PairTicketResult {
    var m = try membershipFor(gpa, args.config_path);
    defer m.done();
    const ticket = try m.service.ticket(args.address, nomadfs.nowSeconds());
    var uri_buf: [nomadfs.device.pairing.max_uri_len]u8 = undefined;
    var fingerprint_buf: [19]u8 = undefined;
    return .{
        .uri = try gpa.dupe(u8, try ticket.toUri(&uri_buf)),
        .fingerprint = try gpa.dupe(u8, Identity.formatFingerprint(ticket.fingerprint(), &fingerprint_buf)),
        .nickname = try gpa.dupe(u8, ticket.nicknameSlice()),
    };
}

/// The running node, for services that act on it when there is one.
/// Caller holds g_mutex.
fn runningNode() ?*nomadfs.Node {
    const handle = g_node orelse return null;
    return &handle.node;
}

/// The membership service (device/membership.zig): the running node's, so
/// a change takes effect in the node at once, else one opened from the
/// configuration. `done` closes what was opened.
const MembershipRef = struct {
    service: *Membership,
    opened: ?*Membership = null,
    gpa: std.mem.Allocator,
    locked: bool,

    fn done(self: *MembershipRef) void {
        if (self.opened) |o| {
            o.close();
            self.gpa.destroy(o);
        }
        if (self.locked) g_mutex.unlock();
    }
};

fn membershipFor(gpa: std.mem.Allocator, config_path: []const u8) !MembershipRef {
    g_mutex.lock();
    if (g_node) |handle| return .{ .service = handle.node.membership, .gpa = gpa, .locked = true };
    g_mutex.unlock();
    var config = config_mod.parseConfig(gpa, config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    const opened = try gpa.create(Membership);
    errdefer gpa.destroy(opened);
    opened.* = try Membership.open(gpa, config);
    return .{ .service = opened, .opened = opened, .gpa = gpa, .locked = false };
}

/// `invoke("devices_list", { config_path })`: trusted devices.
pub fn devicesList(gpa: std.mem.Allocator, args: ListArgs) ![]DeviceEntry {
    var m = try membershipFor(gpa, args.config_path);
    defer m.done();
    const list = try m.service.devices(gpa);
    defer gpa.free(list);
    const entries = try gpa.alloc(DeviceEntry, list.len);
    for (entries, list) |*out, entry| {
        var fingerprint_buf: [19]u8 = undefined;
        out.* = .{
            .fingerprint = try gpa.dupe(u8, Identity.formatFingerprint(entry.fingerprint(), &fingerprint_buf)),
            .label = try gpa.dupe(u8, entry.labelSlice()),
            .added_at = entry.added_at,
        };
    }
    return entries;
}

/// `invoke("trust_device", { config_path, uri })`.
pub fn trustDevice(gpa: std.mem.Allocator, args: TrustDeviceArgs) !void {
    var m = try membershipFor(gpa, args.config_path);
    defer m.done();
    _ = m.service.trustUri(args.uri, nomadfs.nowSeconds()) catch |err| return switch (err) {
        error.StaleTicket => error.TicketStale,
        error.InvalidTicket, error.ExpiredTicket, error.SignatureVerificationFailed => error.TicketRejected,
        else => err,
    };
}

/// `invoke("revoke_device", { config_path, query })`.
pub fn revokeDevice(gpa: std.mem.Allocator, args: RevokeDeviceArgs) !void {
    var m = try membershipFor(gpa, args.config_path);
    defer m.done();
    // A running node closes its connections and forgets it as a holder
    // (the service's hooks, root.zig).
    _ = try m.service.revoke(args.query, nomadfs.nowSeconds());
}

// ---- Shared folders ----

const fs = nomadfs.fs;

pub const ShareInfo = struct {
    name: []const u8,
    path: []const u8,
    files: u64,
    size: u64,
    /// False until the first scan has something to list; other devices
    /// don't see the share before that.
    ready: bool,
    /// The first scan is still running: other devices see what it has
    /// done so far.
    indexing: bool,
    /// Marked for backup: swarm backup devices keep a copy (fs/backup.zig).
    backup: bool = false,
    /// Why the last scan failed (an error name), until one succeeds.
    scan_error: ?[]const u8 = null,
};

fn shareIndex(handle: *mobile.NodeHandle) !*fs.ShareIndex {
    return handle.node.shares orelse error.StorageDisabled;
}

/// `invoke("shares_local")`: the folders this device shares.
pub fn sharesLocal(gpa: std.mem.Allocator) ![]ShareInfo {
    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return error.NotRunning;
    const snapshot = try (try shareIndex(handle)).snapshot(gpa);
    defer gpa.free(snapshot);
    const out = try gpa.alloc(ShareInfo, snapshot.len);
    const index = try shareIndex(handle);
    for (snapshot, out) |s, *o| {
        o.* = .{ .name = s.name, .path = s.path, .files = s.files, .size = s.size, .ready = s.root != null, .indexing = s.indexing, .backup = index.isBackup(s.name), .scan_error = if (s.scan_error) |e| @errorName(e) else null };
    }
    return out;
}

pub const PickedFolder = struct { path: []const u8, name: []const u8 };

/// Turns the picker's folder id into a path the scanner can read: the path
/// itself on desktops; on Android, the SAF tree URI of a shared-storage
/// folder (`.../tree/primary%3ADCIM%2FCamera`) mapped onto
/// /storage/emulated/0/DCIM/Camera, which all-files access lets us read
/// directly. Folders of other providers (cloud drives) have no path.
pub fn pickedFolder(gpa: std.mem.Allocator, id: []const u8, name: []const u8) !PickedFolder {
    if (!builtin.abi.isAndroid()) return .{ .path = try gpa.dupe(u8, id), .name = try gpa.dupe(u8, name) };
    return .{ .path = try treeUriToPath(gpa, id), .name = try gpa.dupe(u8, name) };
}

fn treeUriToPath(gpa: std.mem.Allocator, uri: []const u8) ![]const u8 {
    const authority = "content://com.android.externalstorage.documents/tree/";
    if (!std.mem.startsWith(u8, uri, authority)) return error.UnsupportedFolder;
    var encoded = uri[authority.len..];
    if (std.mem.indexOfScalar(u8, encoded, '/')) |slash| encoded = encoded[0..slash];
    const doc_id = try percentDecode(gpa, encoded);
    defer gpa.free(doc_id);
    const colon = std.mem.indexOfScalar(u8, doc_id, ':') orelse return error.UnsupportedFolder;
    const volume = doc_id[0..colon];
    const rel = std.mem.trim(u8, doc_id[colon + 1 ..], "/");
    if (std.mem.indexOf(u8, rel, "..") != null or volume.len == 0 or std.mem.indexOfScalar(u8, volume, '/') != null)
        return error.UnsupportedFolder;
    const root = if (std.mem.eql(u8, volume, "primary"))
        try gpa.dupe(u8, "/storage/emulated/0")
    else
        try std.fmt.allocPrint(gpa, "/storage/{s}", .{volume}); // SD cards: /storage/XXXX-XXXX
    defer gpa.free(root);
    if (rel.len == 0) return gpa.dupe(u8, root);
    return std.fs.path.join(gpa, &.{ root, rel });
}

fn percentDecode(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            out[n] = std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch return error.UnsupportedFolder;
            i += 2;
        } else {
            out[n] = text[i];
        }
        n += 1;
    }
    return gpa.realloc(out, n);
}

test "commands: SAF tree URIs map onto shared storage paths" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "content://com.android.externalstorage.documents/tree/primary%3ADCIM%2FCamera", "/storage/emulated/0/DCIM/Camera" },
        .{ "content://com.android.externalstorage.documents/tree/primary%3A", "/storage/emulated/0" },
        .{ "content://com.android.externalstorage.documents/tree/1A2B-3C4D%3APhotos", "/storage/1A2B-3C4D/Photos" },
    };
    for (cases) |c| {
        const path = try treeUriToPath(gpa, c[0]);
        defer gpa.free(path);
        try testing.expectEqualStrings(c[1], path);
    }
    try testing.expectError(error.UnsupportedFolder, treeUriToPath(gpa, "content://com.google.android.apps.docs.storage/tree/abc"));
    try testing.expectError(error.UnsupportedFolder, treeUriToPath(gpa, "content://com.android.externalstorage.documents/tree/primary%3A..%2Fx"));
}

pub const ShareAddArgs = struct { config_path: []const u8, name: []const u8, path: []const u8, backup: bool = false };

/// `invoke("share_add", { config_path, name, path })`: scans the folder,
/// starts sharing it and records it in the config so it survives restarts.
pub fn shareAdd(gpa: std.mem.Allocator, args: ShareAddArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return error.NotRunning;
    try nomadfs.settings.addShare(gpa, args.config_path, &handle.node, args.name, args.path, args.backup);
}

pub const ShareBackupArgs = struct { config_path: []const u8, name: []const u8, on: bool };

/// `invoke("share_backup_set", { config_path, name, on })`: asks the swarm's
/// backup devices to keep a copy of this share, or stops asking (copies
/// already made stay on them).
pub fn shareBackupSet(gpa: std.mem.Allocator, args: ShareBackupArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return error.NotRunning;
    try nomadfs.settings.shareBackup(gpa, args.config_path, &handle.node, args.name, args.on);
}

pub const BackupStatus = struct {
    share: []const u8,
    /// Where it is in the swarm folder: `<device>/<share>`.
    path: []const u8,
    /// Files there now.
    files: usize,
    /// The swarm backup devices, each keeping every swarm file.
    keepers: [][]const u8,
    /// This device is on Wi-Fi (or not a phone): new files go in.
    unmetered: bool,
};

/// `invoke("backup_status")`: for each share marked for backup, where it is
/// in the swarm folder and which backup devices keep it (Node.backupStatus).
pub fn backupStatus(gpa: std.mem.Allocator) ![]BackupStatus {
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    const st = try handle.node.backupStatus(gpa);
    const out = try gpa.alloc(BackupStatus, st.shares.len);
    const unmetered = nomadfs.net.local_addrs.onUnmeteredNetwork();
    for (st.shares, out) |s, *o| o.* = .{ .share = s.share, .path = s.path, .files = s.files, .keepers = st.keepers, .unmetered = unmetered };
    return out;
}

pub const ShareRemoveArgs = struct { config_path: []const u8, name: []const u8 };

/// `invoke("share_remove", { config_path, name })`.
pub fn shareRemove(gpa: std.mem.Allocator, args: ShareRemoveArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return error.NotRunning;
    try nomadfs.settings.removeShare(gpa, args.config_path, &handle.node, args.name);
}

pub const RemoteShare = struct { name: []const u8, cid: []const u8, size: u64, mtime: u64 };
pub const RemoteDevice = struct {
    peer: []const u8, // transport id hex (unchanged: keys browse/download calls)
    nickname: []const u8, // CLAIMED name, untrusted
    shares: []RemoteShare,
    device_id: []const u8, // hex of the authenticated device id ("" if unknown)
    fingerprint: []const u8, // "aaaa-bbbb-cccc-dddd" (same format as devices_list)
    trusted: bool,
    label: []const u8, // trust-store label, "" if not trusted
    mount_name: []const u8, // exactly what the mount shows (device_names.assign)
};

/// A paired device met before (Node.KnownDevice), for the page.
pub const KnownDevice = struct {
    peer: []const u8, // transport id hex, as RemoteDevice's
    label: []const u8,
    state: nomadfs.Node.KnownDevice.State,
    last_seen: i64,
};
pub const Discovery = struct {
    phase: nomadfs.Node.DiscoveryPhase,
    completed_rounds: u32,
    last_finished_at: u64,
    last_failed: bool,
    known: []KnownDevice,
};

/// `invoke("discovery_status")`: what the search for devices is doing and
/// the paired devices with their state now; null without a running node.
pub fn discoveryStatus(gpa: std.mem.Allocator) !?Discovery {
    const handle = mediaAcquire() orelse return null;
    defer mediaRelease();
    const status = handle.node.discoveryStatus();
    const list = try handle.node.knownDevices(gpa);
    // `gpa` is the request's arena (Oriel).
    const known = try gpa.alloc(KnownDevice, list.len);
    for (list, known) |*d, *o| o.* = .{
        .peer = try hexAlloc(gpa, &d.peer.bytes),
        .label = try gpa.dupe(u8, d.member.labelSlice()),
        .state = d.state,
        .last_seen = d.last_seen,
    };
    return .{
        .phase = status.phase,
        .completed_rounds = status.completed_rounds,
        .last_finished_at = status.last_finished_at,
        .last_failed = status.last_failed,
        .known = known,
    };
}

/// `invoke("remote_devices")`: every reachable device and what it shares.
/// Devices that don't answer are left out.
pub fn remoteDevices(gpa: std.mem.Allocator) ![]RemoteDevice {
    // Asks every device: pinned, not g_mutex held, so the app stays usable.
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    if (handle.node.store == null) return error.StorageDisabled;
    const list = try fs.remote.devices(gpa, handle.node.block_manager, handle.node.trust_store);
    // `gpa` is the request's arena (Oriel): the page's copy is all it keeps.
    const out = try gpa.alloc(RemoteDevice, list.len);
    for (list, out) |*d, *o| {
        const shares = try gpa.alloc(RemoteShare, d.shares.len);
        for (d.shares, shares) |s, *os| os.* = .{ .name = s.name, .cid = try hexAlloc(gpa, &s.cid), .size = s.size, .mtime = s.mtime };
        var fp_buf: [19]u8 = undefined;
        o.* = .{
            .peer = try hexAlloc(gpa, &d.peer.bytes),
            .nickname = d.nickname,
            .shares = shares,
            .device_id = if (d.device_id) |did| try hexAlloc(gpa, &did.bytes) else "",
            .fingerprint = try gpa.dupe(u8, d.fingerprint(&fp_buf)),
            .trusted = d.trusted,
            .label = d.label,
            .mount_name = d.mount_name,
        };
    }
    return out;
}

pub const BrowseArgs = struct { peer: []const u8, cid: []const u8 };
pub const BrowseEntry = struct { name: []const u8, cid: []const u8, size: u64, mtime: u64, dir: bool };

/// `invoke("browse", { peer, cid })`: lists a directory of a device's
/// share. Only that directory's block is fetched.
pub fn browse(gpa: std.mem.Allocator, args: BrowseArgs) ![]BrowseEntry {
    // Pinned, not g_mutex held: a slow device doesn't stall the app.
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    var remote = try remoteFor(handle, args.peer);
    const cid = try parseHex32(args.cid);
    const listing = try fs.tree.listDir(gpa, remote.loader(), &cid);
    defer gpa.free(listing.entries);
    const out = try gpa.alloc(BrowseEntry, listing.entries.len);
    for (listing.entries, out) |e, *o| {
        o.* = .{ .name = e.name, .cid = try hexAlloc(gpa, &e.cid), .size = e.size, .mtime = e.mtime, .dir = e.kind == .dir };
    }
    return out;
}

/// `handle`: pinned (mediaAcquire) or under g_mutex.
fn remoteFor(handle: *mobile.NodeHandle, peer_hex: []const u8) !fs.Remote {
    if (handle.node.store == null) return error.StorageDisabled;
    return .{ .block_manager = handle.node.block_manager, .peer = .{ .bytes = try parseHex32(peer_hex) } };
}

pub fn parseHex32(text: []const u8) ![32]u8 {
    if (text.len != 64) return error.InvalidArgument;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return error.InvalidArgument;
    return out;
}

pub fn hexAlloc(gpa: std.mem.Allocator, bytes: *const [32]u8) ![]const u8 {
    const hex = std.fmt.bytesToHex(bytes.*, .lower);
    return gpa.dupe(u8, &hex);
}

pub const ReadRangeArgs = struct { peer: []const u8, cid: []const u8, offset: u64, len: u32 };

/// Largest slice `read_range` returns; previews read files in pieces.
pub const max_range_len: u32 = 4 * 1024 * 1024;

/// `invoke("read_range", { peer, cid, offset, len })`: bytes of a file in
/// a device's share, base64-encoded for the page, which builds a preview
/// from consecutive ranges. Only the blocks covering the range are fetched.
pub fn readRange(gpa: std.mem.Allocator, args: ReadRangeArgs) ![]const u8 {
    return readBase64(gpa, .{ .share = .{ .peer = .{ .bytes = try parseHex32(args.peer) }, .cid = try parseHex32(args.cid) } }, args.offset, args.len);
}

/// Base64 bytes of a file, for previews.
fn readBase64(gpa: std.mem.Allocator, source: nomadfs.Node.FileSource, offset: u64, len: u32) ![]const u8 {
    if (len == 0 or len > max_range_len) return error.InvalidArgument;
    // Pinned, not g_mutex held: a preview from a slow device doesn't stall
    // the rest of the app.
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    const node = &handle.node;
    const buf = try gpa.alloc(u8, len);
    defer gpa.free(buf);
    const n = try node.readFile(gpa, source, offset, buf);
    return base64Alloc(gpa, buf[0..n]);
}

pub fn base64Alloc(gpa: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(out, bytes);
}

// ---- Swarm folder: one folder every device reads and writes ----

// @atlas allow: duplicate_shape: SwarmFolder.Item for the page: CIDs as hex text.
pub const SwarmItem = struct {
    name: []const u8,
    path: []const u8,
    dir: bool,
    size: u64,
    mtime: u64,
    cid: []const u8,
    author: []const u8,
    author_id: []const u8,
};
pub const SwarmListing = struct { items: []SwarmItem, entries: usize, peers_synced: u32, peers_failed: u32, last_sync: u64 };
pub const SwarmDirArgs = struct { dir: []const u8 };

/// The swarm folder, its node held until mediaRelease (which the caller
/// owes on success): for what reads or writes the disk or asks other
/// devices, so that every other command goes on meanwhile.
fn swarmAcquire() !*fs.SwarmFolder {
    const handle = mediaAcquire() orelse return error.NotRunning;
    return handle.node.swarm orelse {
        mediaRelease();
        return error.StorageDisabled;
    };
}

/// Caller holds g_mutex.
fn swarmFolder() !*fs.SwarmFolder {
    const handle = g_node orelse return error.NotRunning;
    return handle.node.swarm orelse error.StorageDisabled;
}

/// `swarm_list { dir }`: a folder of the swarm folder ("" = top).
pub fn swarmList(gpa: std.mem.Allocator, args: SwarmDirArgs) !SwarmListing {
    const folder = try swarmAcquire();
    defer mediaRelease();
    const items = try folder.list(gpa, args.dir);
    const out = try gpa.alloc(SwarmItem, items.len);
    for (items, out) |it, *o| {
        o.* = .{
            .name = it.name,
            .path = it.path,
            .dir = it.dir,
            .size = it.size,
            .mtime = it.mtime,
            .cid = if (it.cid) |c| try hexAlloc(gpa, &c) else "",
            .author = it.author,
            .author_id = if (it.author_id) |a| try hexAlloc(gpa, &a) else "",
        };
    }
    const st = folder.status();
    return .{ .items = out, .entries = st.entries, .peers_synced = st.peers_synced, .peers_failed = st.peers_failed, .last_sync = st.last_sync };
}

pub const BackupArgs = struct { config_path: []const u8, on: bool };

pub const BackupInfo = struct {
    /// Not offered on phones: a backup copies the whole folder.
    supported: bool,
    enabled: bool,
    /// The node is running (else the counts are 0).
    running: bool,
    files: usize = 0,
    backed_up: usize = 0,
    bytes: u64 = 0,
    unreachable_files: usize = 0,
    last_round: u64 = 0,
    /// The swarm's copies setting (device/policy.zig).
    copies: u8 = 1,
    /// This device keeps copies of other devices' files.
    accept_copies: bool = true,
    /// Files it keeps for others (backup or placement).
    kept_copies: usize = 0,
    /// Deep backup: the swarm backup goes to the archive (cold) target.
    deep_backup: bool = false,
    /// A cold target (GLACIER, DEEP_ARCHIVE) is configured on this device.
    archive_target: bool = false,
    /// The archive target's last upload in this run of the node (Unix
    /// seconds; 0: none yet), the files it left out waiting for blocks,
    /// and whether its last try failed.
    archive_last_upload: u64 = 0,
    archive_waiting: usize = 0,
    archive_failed: bool = false,
};

pub const SwarmCopiesArgs = struct { config_path: []const u8, copies: u8 };
pub const AcceptCopiesArgs = struct { config_path: []const u8, on: bool };

const backup_supported = !builtin.abi.isAndroid();

/// `swarm_backup_status { config_path }`: whether this device keeps a copy
/// of the whole swarm folder, and how far it got; the swarm's copies
/// setting and whether this device accepts copies.
pub fn swarmBackupStatus(gpa: std.mem.Allocator, args: ListArgs) !BackupInfo {
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        if (swarmFolder()) |folder| {
            const st = folder.backupStatus();
            const handle = g_node.?;
            const policy = handle.node.policy;
            const reps = policy.copies();
            const accept = acceptsCopiesForIdentity(policy, handle.node.device_identity);
            if (!backup_supported) return .{ .supported = false, .enabled = false, .running = true, .copies = reps, .accept_copies = accept, .kept_copies = st.backed_up };
            const archive = handle.node.archiveStatus();
            return .{
                .deep_backup = handle.node.deepBackup(),
                .archive_target = archive != null,
                .archive_last_upload = if (archive) |s| s.last_upload else 0,
                .archive_waiting = if (archive) |s| s.waiting_files else 0,
                .archive_failed = if (archive) |s| s.failure != null else false,
                .supported = true,
                .accept_copies = accept,
                .kept_copies = st.backed_up,
                .enabled = st.enabled,
                .running = true,
                .files = st.files,
                .backed_up = st.backed_up,
                .bytes = st.bytes,
                .unreachable_files = st.unreachable_files,
                .last_round = st.last_round,
                .copies = reps,
            };
        } else |_| {}
    }
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    return .{
        .supported = backup_supported,
        .enabled = config.storage.swarm_backup,
        .running = false,
        .accept_copies = config.storage.accept_copies,
        .deep_backup = config.storage.deep_backup,
        .archive_target = nomadfs.offsite_worker.hasArchive(config.backup_targets),
    };
}

/// One offsite target for the settings page. Times are Unix seconds.
pub const OffsiteTarget = struct {
    name: []const u8,
    /// Where it goes, as the configuration says: no secret among them.
    endpoint: []const u8,
    bucket: []const u8,
    prefix: []const u8,
    encrypt: bool,
    /// The owner typed the recovery words back (`offsite_words_confirm`).
    words_confirmed: bool,
    /// Runs asked by hand that ended since the node started: the one
    /// `offsite_run` started is over once this passed what it answered.
    manual_runs: u64,
    /// The last upload made the target's key (its recovery words are new),
    /// or took another target's.
    new_key: bool,
    reused_key: bool,
    storage_class: []const u8,
    /// "daily", "weekly" or "monthly".
    schedule: []const u8,
    /// A GLACIER or DEEP_ARCHIVE target.
    cold: bool,
    uploading: bool,
    /// Why this device doesn't upload to it; "" when it does.
    not_uploading: []const u8,
    running: bool,
    requested: bool,
    /// The last upload since the node started (0, "": none yet).
    last_upload: u64,
    snapshot: []const u8,
    uploaded_blocks: u64,
    uploaded_bytes: u64,
    /// Files that upload left out: their blocks were not all here.
    waiting_files: u64,
    /// The error the last look at the target ended with; "" for none.
    failure: []const u8,
    /// Packs waiting for their minimum storage time to end, and when the
    /// first and the last may be removed.
    deferred_packs: u64,
    deferred_first: u64,
    deferred_last: u64,
};

pub const OffsiteInfo = struct {
    supported: bool = true,
    /// The node runs here: the targets carry how its uploads go.
    running: bool = false,
    swarm_backup: bool = false,
    deep_backup: bool = false,
    /// Deep backup is on and no target is an archive.
    archive_missing: bool = false,
    targets: []OffsiteTarget = &.{},
};

/// `offsite_status { config_path }`: the offsite (S3) backup targets and
/// how their uploads go, from the running node's uploader, else from the
/// configuration. What `nomadfs backup` and the local API's `backup`
/// answer from (backup/service.zig); no bucket is asked.
pub fn offsiteStatus(gpa: std.mem.Allocator, args: ListArgs) !OffsiteInfo {
    if (!backup_supported) return .{ .supported = false };
    const service = nomadfs.backup_service;
    var running = true;
    var all: service.Overview = live: {
        {
            g_mutex.lock();
            defer g_mutex.unlock();
            if (runningNode()) |node| break :live node.backupOverview(gpa) catch |err| switch (err) {
                error.BackupNotConfigured => return .{ .running = true, .swarm_backup = node.swarm_backup.load(.acquire), .deep_backup = node.deepBackup() },
                else => return err,
            };
        }
        running = false;
        var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
        defer config.deinit(gpa);
        break :live try service.overviewOf(gpa, config.backup_targets, .{ .swarm_backup = config.storage.swarm_backup, .deep_backup = config.storage.deep_backup });
    };
    defer service.deinitOverview(gpa, &all);
    const targets = try gpa.alloc(OffsiteTarget, all.targets.len);
    for (all.targets, targets) |t, *out| out.* = .{
        .name = try gpa.dupe(u8, t.name),
        .endpoint = try gpa.dupe(u8, t.endpoint),
        .bucket = try gpa.dupe(u8, t.bucket),
        .prefix = try gpa.dupe(u8, t.prefix),
        .encrypt = t.encrypt,
        .words_confirmed = t.words_confirmed,
        .manual_runs = t.manual_runs,
        .new_key = t.new_key,
        .reused_key = t.reused_key,
        .storage_class = @tagName(t.storage_class),
        .schedule = @tagName(t.schedule),
        .cold = t.cold,
        .uploading = t.gate == .uploading,
        .not_uploading = t.not_uploading,
        .running = t.running,
        .requested = t.requested,
        .last_upload = t.last_upload,
        .snapshot = try gpa.dupe(u8, t.snapshot),
        .uploaded_blocks = t.uploaded_blocks,
        .uploaded_bytes = t.uploaded_bytes,
        .waiting_files = t.waiting_files,
        .failure = t.failure orelse "",
        .deferred_packs = t.deferred_packs,
        .deferred_first = t.deferred_first,
        .deferred_last = t.deferred_last,
    };
    return .{ .running = running, .swarm_backup = all.swarm_backup, .deep_backup = all.deep_backup, .archive_missing = all.archive_missing, .targets = targets };
}

pub const OffsiteAddArgs = struct {
    config_path: []const u8,
    endpoint: []const u8,
    region: []const u8 = "",
    bucket: []const u8,
    prefix: []const u8 = "",
    /// "" (STANDARD) or a storage class by name; "" (daily) or a schedule.
    storage_class: []const u8 = "",
    schedule: []const u8 = "",
    encrypt: bool = true,
    access_key_id: []const u8,
    secret_access_key: []const u8,
};

/// What a change of the targets did: the target's name, and "live" when
/// the running node took it, "restart" when it waits for the next start.
pub const OffsiteChange = struct { name: []const u8, applied: []const u8 };

/// `offsite_add { config_path, endpoint, region, bucket, prefix,
/// storage_class, schedule, encrypt, access_key_id, secret_access_key }`:
/// a new backup bucket (backup/service.zig `addTarget`, as `nomadfs backup
/// add`): the keys go to their own owner-only file, the rest to the
/// configuration, and the running node takes the target at once. The
/// service names it ("s3", "archive", ...).
pub fn offsiteAdd(gpa: std.mem.Allocator, args: OffsiteAddArgs) !OffsiteChange {
    if (!backup_supported) return error.Unsupported;
    // The keys came in the command's own message: wiped once written.
    defer std.crypto.secureZero(u8, @constCast(args.secret_access_key));
    defer std.crypto.secureZero(u8, @constCast(args.access_key_id));
    g_mutex.lock();
    defer g_mutex.unlock();
    const added = try nomadfs.backup_service.addTarget(gpa, std.Io.Threaded.global_single_threaded.io(), args.config_path, runningNode(), .{
        .endpoint = args.endpoint,
        .region = args.region,
        .bucket = args.bucket,
        .prefix = args.prefix,
        .storage_class = args.storage_class,
        .schedule = args.schedule,
        .encrypt = args.encrypt,
        .access_key_id = args.access_key_id,
        .secret_access_key = args.secret_access_key,
    });
    return .{ .name = added.name, .applied = if (added.applied == .live or g_node == null) "live" else "restart" };
}

pub const OffsiteNameArgs = struct { config_path: []const u8, name: []const u8 };

/// `offsite_remove { config_path, name }`: forgets the target on this
/// device (its section, and the keys file `offsite_add` wrote). The bucket
/// and everything in it stay.
pub fn offsiteRemove(gpa: std.mem.Allocator, args: OffsiteNameArgs) !OffsiteChange {
    if (!backup_supported) return error.Unsupported;
    g_mutex.lock();
    defer g_mutex.unlock();
    const applied = try nomadfs.backup_service.removeTarget(gpa, std.Io.Threaded.global_single_threaded.io(), args.config_path, runningNode(), args.name);
    return .{ .name = try gpa.dupe(u8, args.name), .applied = if (applied == .live or g_node == null) "live" else "restart" };
}

pub const OffsiteRun = struct { name: []const u8, manual_runs: u64 };

/// `offsite_run { config_path, name }`: "Back up now", handed to the
/// running node's uploader. Returns at once; the upload is over, well or
/// with a `failure`, once the target's `manual_runs` in `offsite_status`
/// passed the number answered here.
pub fn offsiteRun(gpa: std.mem.Allocator, args: OffsiteNameArgs) !OffsiteRun {
    if (!backup_supported) return error.Unsupported;
    g_mutex.lock();
    defer g_mutex.unlock();
    const node = runningNode() orelse return error.NotRunning;
    const started = try node.requestBackup(gpa, args.name);
    return .{ .name = started.name, .manual_runs = started.manual_runs };
}

pub const OffsiteCheck = struct { packs: u64, blocks: u64 };

/// `offsite_check { config_path, name }`: checks the backup by listing
/// the bucket: every pack is there with all its bytes, the index and the
/// snapshots open with this device's key, every block they name is
/// indexed. No pack is downloaded. Asks the bucket: it takes a while.
pub fn offsiteCheck(gpa: std.mem.Allocator, args: OffsiteNameArgs) !OffsiteCheck {
    if (!backup_supported) return error.Unsupported;
    const service = nomadfs.backup_service;
    var result = try service.execute(gpa, std.Io.Threaded.global_single_threaded.io(), .{ .action = .verify, .listing = true, .target = args.name, .config_path = args.config_path });
    defer service.deinitResult(gpa, &result);
    const check = result.check orelse return error.Unexpected;
    return .{ .packs = check.packs, .blocks = check.blocks };
}

/// `offsite_words { config_path, name }`: the target's 24 recovery
/// words, read from the bucket with this device's key. They open the
/// backup when every device is gone: the page shows them and keeps no copy.
pub fn offsiteWords(gpa: std.mem.Allocator, args: OffsiteNameArgs) ![]const u8 {
    if (!backup_supported) return error.Unsupported;
    const service = nomadfs.backup_service;
    var result = try service.execute(gpa, std.Io.Threaded.global_single_threaded.io(), .{ .action = .@"recovery-key", .target = args.name, .config_path = args.config_path });
    defer service.deinitResult(gpa, &result);
    return gpa.dupe(u8, result.recovery_phrase orelse return error.Unexpected);
}

/// `offsite_words_confirm { config_path, name }`: the owner typed the
/// words back; saved with the target so no front end warns again.
pub fn offsiteWordsConfirm(gpa: std.mem.Allocator, args: OffsiteNameArgs) !void {
    if (!backup_supported) return error.Unsupported;
    g_mutex.lock();
    defer g_mutex.unlock();
    try nomadfs.backup_service.confirmWords(gpa, args.config_path, runningNode(), args.name);
}

/// `swarm_backup_set { config_path, on }`: saved in the config
/// (`swarm_backup`), and applied to the running node at once.
pub fn swarmBackupSet(gpa: std.mem.Allocator, args: BackupArgs) !BackupInfo {
    if (!backup_supported) return error.Unsupported;
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        try nomadfs.settings.swarmBackup(gpa, args.config_path, runningNode(), args.on);
    }
    return swarmBackupStatus(gpa, .{ .config_path = args.config_path });
}

/// `deep_backup_set { config_path, on }`: send the whole swarm backup to
/// the archive target. Saved in the config (`deep_backup`) and applied to
/// the running node at once; turning it on turns swarm backup on.
pub fn deepBackupSet(gpa: std.mem.Allocator, args: BackupArgs) !BackupInfo {
    if (!backup_supported) return error.Unsupported;
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        try nomadfs.settings.deepBackup(gpa, args.config_path, runningNode(), args.on);
    }
    return swarmBackupStatus(gpa, .{ .config_path = args.config_path });
}

/// `swarm_copies_set { config_path, copies }`: the swarm's `copies`,
/// signed by this device and spread to the others (device/policy.zig).
pub fn swarmCopiesSet(gpa: std.mem.Allocator, args: SwarmCopiesArgs) !BackupInfo {
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        try nomadfs.settings.copies(runningNode() orelse return error.NotRunning, args.copies);
    }
    return swarmBackupStatus(gpa, .{ .config_path = args.config_path });
}

/// `accept_copies_set { config_path, on }`: whether this device keeps
/// copies of other devices' swarm files. Saved in the config
/// (`accept_copies`) and signed into the swarm's policy at once.
pub fn acceptCopiesSet(gpa: std.mem.Allocator, args: AcceptCopiesArgs) !BackupInfo {
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        try nomadfs.settings.acceptCopies(gpa, args.config_path, runningNode(), args.on);
    }
    return swarmBackupStatus(gpa, .{ .config_path = args.config_path });
}

/// `swarm_sync`: pull every reachable device's changes now.
pub fn swarmSync() !usize {
    // Asks every device: holds the node, not g_mutex.
    const swarm = try swarmAcquire();
    defer mediaRelease();
    return swarm.syncNow();
}

/// `swarm_add_file { dir }`: the system file picker, then the picked
/// file is added to `dir`. Returns its name, or null when cancelled.
pub fn swarmAddFile(gpa: std.mem.Allocator, dir: []const u8, picked_path: []const u8) ![]const u8 {
    const name = std.fs.path.basename(picked_path);
    if (!nomadfs.storage.dag.codec.isValidName(name)) return error.InvalidName;
    // Reads the whole file: holds the node, not g_mutex.
    const swarm = try swarmAcquire();
    defer mediaRelease();
    try swarm.addFile(dir, name, picked_path);
    return gpa.dupe(u8, name);
}

/// A folder add as the page reads it: `stopped_by` is "none",
/// "storage_full", "not_synced", "no_space" or "failed".
pub const FolderAdded = struct {
    files: usize,
    folders: usize,
    skipped: usize,
    cancelled: bool,
    stopped_by: []const u8,

    fn of(t: fs.SwarmFolder.TreeAdded) FolderAdded {
        return .{
            .files = t.files,
            .folders = t.folders,
            .skipped = t.skipped,
            .cancelled = t.cancelled,
            .stopped_by = @tagName(t.stopped_by),
        };
    }
};

test "FolderAdded: stopped_by is the reason's name" {
    const a = FolderAdded.of(.{ .files = 2, .stopped_by = .storage_full });
    try std.testing.expectEqual(@as(usize, 2), a.files);
    try std.testing.expectEqualStrings("storage_full", a.stopped_by);
    try std.testing.expectEqualStrings("none", FolderAdded.of(.{}).stopped_by);
}

/// `swarm_add_folder { dir }` (after the folder picker): the local folder
/// at `local_dir`, with everything in it, into `dir`. Holds the node, not
/// `g_mutex`, while it reads: a big folder takes a while, and the listing
/// keeps refreshing meanwhile.
pub fn swarmAddFolder(dir: []const u8, local_dir: []const u8) !FolderAdded {
    var stop: std.atomic.Value(bool) = .init(false);
    // Registered before the node is held: a close that started refuses it
    // here, or its stopAdds reaches this add's own flag.
    try g_adds.register(&stop);
    defer g_adds.unregister(&stop);
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    const swarm = handle.node.swarm orelse return error.StorageDisabled;
    return .of(try swarm.addTree(dir, local_dir, &stop));
}

/// Folder adds in progress, each with its own stop flag: stopping one never
/// touches another's, and none can clear a close's stop.
const AddSet = struct {
    const max = 16;
    mutex: nomadfs.sync.Mutex = .{},
    flags: [max]?*std.atomic.Value(bool) = @splat(null),
    /// Set by stopAll (the node is closing), cleared by allow when a node
    /// opens: no folder add starts in between.
    closing: bool = false,

    fn register(self: *AddSet, flag: *std.atomic.Value(bool)) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closing) return error.NotRunning;
        for (&self.flags) |*f| if (f.* == null) {
            f.* = flag;
            return;
        };
        return error.Busy;
    }

    fn unregister(self: *AddSet, flag: *std.atomic.Value(bool)) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.flags) |*f| if (f.* == flag) {
            f.* = null;
        };
    }

    fn stopAll(self: *AddSet) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closing = true;
        for (self.flags) |f| if (f) |flag| flag.store(true, .release);
    }

    fn allow(self: *AddSet) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closing = false;
    }
};

var g_adds: AddSet = .{};

/// Stops folder adds in progress (they answer what they added so far,
/// `cancelled`) and refuses new ones until a node opens; part of
/// before_node_close.
pub fn stopAdds() void {
    g_adds.stopAll();
}

test "AddSet: close stops every add, refuses new ones, open allows them" {
    var set: AddSet = .{};
    var a: std.atomic.Value(bool) = .init(false);
    var b: std.atomic.Value(bool) = .init(false);
    try set.register(&a);
    try set.register(&b);
    set.unregister(&b);
    set.stopAll();
    try std.testing.expect(a.load(.acquire));
    try std.testing.expect(!b.load(.acquire));
    var c: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.NotRunning, set.register(&c));
    set.allow();
    try set.register(&c);
    try std.testing.expect(!c.load(.acquire));
}

// ---- Uploads: files the page reads (picked or dropped) sent in pieces ----
// The node's upload service (fs/uploads.zig) keeps them; these only decode
// the page's arguments and forward. Closing the node drops its uploads.

/// Moves on every nodeOpen and nodeClose: a page's batch belongs to the
/// node it began on.
var g_node_session: std.atomic.Value(u64) = .init(0);

/// Whether work begun in `session` may still go on (the node it began on
/// is the one running).
fn sessionCurrent(session: u64) bool {
    return session == g_node_session.load(.acquire);
}

/// A page command given the `session` its batch began in is refused once
/// the node restarted: the batch never lands half on the next node.
fn checkSession(session: ?u64) !void {
    if (session) |s| if (!sessionCurrent(s)) return error.NotRunning;
}

test "checkSession: no session passes, a stale one is refused" {
    const now = g_node_session.load(.acquire);
    try checkSession(null);
    try checkSession(now);
    _ = g_node_session.fetchAdd(1, .acq_rel);
    defer _ = g_node_session.fetchSub(1, .acq_rel);
    try std.testing.expectError(error.NotRunning, checkSession(now));
    try checkSession(null);
}

/// The running node's upload service, held (pair with mediaRelease).
fn acquireUploads() !*fs.uploads.Uploads {
    const handle = mediaAcquire() orelse return error.NotRunning;
    errdefer mediaRelease();
    return handle.node.uploads orelse error.StorageDisabled;
}

pub const UploadBeginArgs = struct {
    dir: []const u8,
    name: []const u8,
    size: u64,
    /// The file's own modified time (File.lastModified), ms since 1970.
    mtime_ms: ?u64 = null,
    /// node_state's session when the page's batch began; refused if stale.
    session: ?u64 = null,
};

/// `swarm_upload_begin { dir, name, size, mtime_ms, session? }`: an upload's id, for
/// its pieces.
pub fn swarmUploadBegin(args: UploadBeginArgs) !u64 {
    const uploads = try acquireUploads();
    defer mediaRelease();
    // Held: the session can't move until the node is released.
    try checkSession(args.session);
    return uploads.begin(args.dir, args.name, args.size, if (args.mtime_ms) |ms| ms / 1000 else null);
}

pub const UploadChunkArgs = struct { id: u64, offset: u64, data: []const u8 };

/// `swarm_upload_chunk { id, offset, data }`: the next piece, base64.
/// Pieces come in order; one at `offset` already written is ignored (a
/// retry), any other offset is error.BadOffset.
pub fn swarmUploadChunk(gpa: std.mem.Allocator, args: UploadChunkArgs) !void {
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(args.data) catch return error.InvalidArgument;
    if (len > fs.uploads.Uploads.max_chunk_len) return error.InvalidArgument;
    const bytes = try gpa.alloc(u8, len);
    defer gpa.free(bytes);
    decoder.decode(bytes, args.data) catch return error.InvalidArgument;

    const uploads = try acquireUploads();
    defer mediaRelease();
    return uploads.chunk(args.id, args.offset, bytes);
}

pub const UploadIdArgs = struct { id: u64 };

/// `swarm_upload_finish { id }`: every piece is in; the file goes into the
/// swarm folder (replacing what has its path, as Add does). Its name.
pub fn swarmUploadFinish(gpa: std.mem.Allocator, args: UploadIdArgs) ![]const u8 {
    const uploads = try acquireUploads();
    defer mediaRelease();
    return uploads.finish(gpa, args.id);
}

/// `swarm_upload_cancel { id }`: drops an upload and its pieces.
pub fn swarmUploadCancel(args: UploadIdArgs) void {
    const uploads = acquireUploads() catch return; // no node: no uploads
    defer mediaRelease();
    uploads.cancel(args.id);
}

pub const SwarmNameArgs = struct { dir: []const u8, name: []const u8 };

pub const SwarmMkdirArgs = struct {
    dir: []const u8,
    name: []const u8,
    /// node_state's session when the page's batch began; refused if stale.
    session: ?u64 = null,
};

/// `swarm_mkdir { dir, name, session? }`.
pub fn swarmMkdir(args: SwarmMkdirArgs) !void {
    const swarm = try swarmAcquire(); // and with it the session
    defer mediaRelease();
    try checkSession(args.session);
    try swarm.makeDir(args.dir, args.name); // exact: the page trims what it types
}

pub const SwarmPathArgs = struct { path: []const u8 };

/// `swarm_delete { path }`: a file, or a folder and everything in it.
pub fn swarmDelete(args: SwarmPathArgs) !void {
    const swarm = try swarmAcquire();
    defer mediaRelease();
    try swarm.remove(args.path);
}

pub const SwarmPathsArgs = struct { paths: []const []const u8 };

/// `swarm_delete_many { paths }`: files and folders, in one manifest write.
/// Answers how many were deleted (paths already gone are skipped).
/// Holds the node, not g_mutex: a big delete takes a while.
pub fn swarmDeleteMany(args: SwarmPathsArgs) !usize {
    const swarm = try swarmAcquire();
    defer mediaRelease();
    return swarm.removeMany(args.paths);
}

pub const SwarmRenameArgs = struct { path: []const u8, name: []const u8 };

/// `swarm_rename { path, name }`: in place, same parent folder.
pub fn swarmRename(args: SwarmRenameArgs) !void {
    const swarm = try swarmAcquire();
    defer mediaRelease();
    try swarm.rename(args.path, std.mem.trim(u8, args.name, " \t"));
}

pub const SwarmMoveArgs = struct { path: []const u8, to_dir: []const u8 };

/// `swarm_move { path, to_dir }`: a file or folder into another folder of
/// the swarm folder ("" = the top), keeping its name.
pub fn swarmMove(gpa: std.mem.Allocator, args: SwarmMoveArgs) !void {
    const dir = std.mem.trim(u8, args.to_dir, " \t/");
    const name = std.fs.path.basename(args.path);
    const dest = if (dir.len == 0) try gpa.dupe(u8, name) else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
    const swarm = try swarmAcquire();
    defer mediaRelease();
    try swarm.move(args.path, dest, .{});
}

// ---- File details (how NomadFS stores a file) ----

pub const FileDetailsArgs = struct {
    cid: []const u8,
    /// The device sharing the file (Browse), or
    peer: ?[]const u8 = null,
    /// the swarm folder file's author (Swarm folder).
    author_id: ?[]const u8 = null,
};

pub const ChunkInfo = struct { offset: u64, size: u64, cid: []const u8, where: []const u8 };

pub const FileDetails = struct {
    cid: []const u8,
    size: u64,
    /// Levels of parent blocks above the chunks.
    depth: u32,
    parents: u32,
    chunks: usize,
    chunk_min: u64,
    chunk_avg: u64,
    chunk_max: u64,
    /// Chunks by where this device holds them.
    kept: usize,
    cached: usize,
    external: usize,
    missing: usize,
    /// Every chunk's size and where it is (0 kept, 1 read cache, 2 the
    /// shared file itself, 3 not here), in file order, for the chunk map.
    sizes: []u64,
    /// Numbers, not `[]u8`: JSON writes a `[]u8` as a string.
    states: []u32,
    /// The first chunks, for a table.
    first: []ChunkInfo,
    /// The chunker's bounds (FastCDC).
    chunker_min: u64,
    chunker_avg: u64,
    chunker_max: u64,
};

/// `invoke("file_details", { cid, peer | author_id })`: the file's DAG and
/// chunks, and where this device holds each chunk. Loads only parent blocks
/// (and one chunk), never the whole file.
pub fn fileDetails(gpa: std.mem.Allocator, args: FileDetailsArgs) !FileDetails {
    const root = try parseHex32(args.cid);
    // The walk may fetch blocks from other devices: hold the node, not g_mutex.
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    const store = handle.node.store orelse return error.StorageDisabled;
    // From the holders a read would use (Node.inspectFile).
    const source: nomadfs.Node.FileSource = if (args.peer) |p|
        .{ .share = .{ .peer = .{ .bytes = try parseHex32(p) }, .cid = root } }
    else
        .{ .swarm = .{ .cid = root, .author = try parseHex32(args.author_id orelse return error.InvalidArgument) } };
    const info = try handle.node.inspectFile(gpa, source);
    var d: FileDetails = .{
        .cid = try gpa.dupe(u8, args.cid),
        .size = 0,
        .depth = info.depth,
        .parents = info.parents,
        .chunks = info.chunks.len,
        .chunk_min = std.math.maxInt(u64),
        .chunk_avg = 0,
        .chunk_max = 0,
        .kept = 0,
        .cached = 0,
        .external = 0,
        .missing = 0,
        .sizes = try gpa.alloc(u64, info.chunks.len),
        .states = try gpa.alloc(u32, info.chunks.len),
        .first = try gpa.alloc(ChunkInfo, @min(info.chunks.len, 8)),
        .chunker_min = (nomadfs.storage.chunker.Params{}).min_size,
        .chunker_avg = (nomadfs.storage.chunker.Params{}).avg_size,
        .chunker_max = (nomadfs.storage.chunker.Params{}).max_size,
    };
    for (info.chunks, 0..) |c, i| {
        d.size +|= c.size;
        d.chunk_min = @min(d.chunk_min, c.size);
        d.chunk_max = @max(d.chunk_max, c.size);
        d.sizes[i] = c.size;
        const where = store.locate(&c.cid);
        d.states[i] = @intFromEnum(where);
        switch (where) {
            .kept => d.kept += 1,
            .cached => d.cached += 1,
            .external => d.external += 1,
            .missing => d.missing += 1,
        }
        if (i < d.first.len) d.first[i] = .{ .offset = c.offset, .size = c.size, .cid = try hexAlloc(gpa, &c.cid), .where = @tagName(where) };
    }
    if (info.chunks.len == 0) d.chunk_min = 0 else d.chunk_avg = d.size / info.chunks.len;
    return d;
}

pub const DeviceInfoArgs = struct { peer: ?[]const u8 = null };

/// node_info.Info with its texts as strings, for JSON.
// @atlas allow: duplicate_shape: node_info.Info for the page: texts as strings.
pub const DeviceInfo = struct {
    version: []const u8,
    platform: []const u8,
    uptime_s: u64,
    disk_total: u64,
    disk_free: u64,
    kept_bytes: u64,
    kept_blocks: u64,
    cache_bytes: u64,
    cache_limit: u64,
    quota: u64,
    peers: u32,
    connections: u32,
    trusted: u32,
    shares: u32,
    shares_failing: u32,
    shares_indexing: u32,
    swarm_files: u32,
    swarm_last_sync: u64,
    swarm_backup: bool,
    swarm_backed_up: u32,
    swarm_unreachable: u32,
    unmetered: bool,
    bytes_sent: u64,
    bytes_received: u64,
    deep_backup: bool,
};

/// `invoke("device_info", { peer? })`: what a device reports about itself
/// (GET_NODE_INFO), asked now; this device's own without `peer`. Fails with
/// NotTrusted when the device doesn't trust this one, and with
/// NeedsUpdate when it is too old to answer.
pub fn deviceInfo(gpa: std.mem.Allocator, args: DeviceInfoArgs) !DeviceInfo {
    // Asking takes a round trip: hold the node, not g_mutex.
    const handle = mediaAcquire() orelse return error.NotRunning;
    defer mediaRelease();
    const info: nomadfs.node_info.Info = if (args.peer) |p| blk: {
        const peer: NodeID = .{ .bytes = try parseHex32(p) };
        const bm = handle.node.block_manager;
        const conn = try bm.connectTo(peer);
        defer conn.deinit();
        const bytes = bm.dht_node.fetchNodeInfo(conn, gpa) catch |err| switch (err) {
            error.NotTrusted => return err,
            // An older device drops the request it can't read.
            error.EndOfStream, error.InvalidResponse, error.ConnectionResetByPeer => return error.NeedsUpdate,
            else => return err,
        };
        break :blk nomadfs.node_info.decode(bytes) catch return error.NeedsUpdate;
    } else try handle.node.info_provider.info(gpa);
    var out: DeviceInfo = undefined;
    inline for (std.meta.fields(DeviceInfo)) |f| {
        const v = @field(info, f.name);
        @field(out, f.name) = if (@TypeOf(v) == nomadfs.node_info.Info.Text) try gpa.dupe(u8, v.slice()) else v;
    }
    return out;
}

pub const SwarmRangeArgs = struct { cid: []const u8, author_id: []const u8, offset: u64, len: u32 };

/// `swarm_read_range`: base64 bytes of a swarm file, for previews.
pub fn swarmReadRange(gpa: std.mem.Allocator, args: SwarmRangeArgs) ![]const u8 {
    return readBase64(gpa, .{ .swarm = .{ .cid = try parseHex32(args.cid), .author = try parseHex32(args.author_id) } }, args.offset, args.len);
}

// ---- Mounting: FUSE on desktop Linux, WebDAV on macOS and Windows ----

const can_mount = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const can_webdav = nomadfs.webdav_mount.supported;

/// The WebDAV mount (macOS, Windows), from its server's start; `at` is set
/// once the system has mounted it.
var g_webdav: ?*nomadfs.webdav_mount.Mount = null;
/// Mounting or unmounting g_webdav, outside g_mutex (mount_webdav, umount
/// and `net use` can take seconds). Guarded by g_mutex.
var g_webdav_busy = false;
/// Its server was stopped meanwhile (the node is going, or Stop during a
/// mount): the busy call frees it when its command returns. Guarded by
/// g_mutex.
var g_webdav_abandoned = false;

/// Opens a folder in the system's file manager where xdg-open isn't the
/// way (macOS, Windows): set by main.zig to Oriel's App.openPath.
pub var open_folder: ?*const fn (path: [:0]const u8) void = null;

const MountJob = struct {
    mount: if (can_mount) fs.fuse.Mount else void,
    thread: std.Thread,
    /// Points into `g_mount_path`, never a heap copy.
    path: [:0]u8,
    failed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
};

var g_mount: ?*MountJob = null;

/// The mount point of the live job. Static, because emergencyUnmount reads
/// it without the lock: a heap copy freed with the job would be a
/// use-after-free from the signal handler.
var g_mount_path: [std.fs.max_path_bytes:0]u8 = undefined;
/// True from before the serve thread starts until its job is freed. The
/// signal handler checks this, never the job.
var g_mount_active: std.atomic.Value(bool) = .init(false);

/// Copies `path` into g_mount_path. Caller holds g_mutex and no job is live.
fn setMountPath(path: []const u8) ![:0]u8 {
    if (path.len >= g_mount_path.len) return error.InvalidPath;
    @memcpy(g_mount_path[0..path.len], path);
    g_mount_path[path.len] = 0;
    return g_mount_path[0..path.len :0];
}

pub const MountStatus = struct {
    supported: bool,
    mounted: bool,
    path: []const u8,
    default_path: []const u8,
};

/// `invoke("mount_status")`.
pub fn mountStatus(gpa: std.mem.Allocator) !MountStatus {
    g_mutex.lock();
    defer g_mutex.unlock();
    reapMountLocked();
    const supported = can_mount or can_webdav;
    const default_path = defaultMountPath(gpa) catch try gpa.dupe(u8, "");
    if (g_webdav) |m| return .{ .supported = supported, .mounted = true, .path = try gpa.dupe(u8, m.at orelse m.url()), .default_path = default_path };
    if (g_mount) |job| return .{ .supported = supported, .mounted = true, .path = try gpa.dupe(u8, job.path), .default_path = default_path };
    return .{ .supported = supported, .mounted = false, .path = "", .default_path = default_path };
}

/// ~/NomadFS; on Windows a free drive letter (`*`).
fn defaultMountPath(gpa: std.mem.Allocator) ![]const u8 {
    if (builtin.os.tag == .windows) return gpa.dupe(u8, "*");
    const home = nomadfs.env.getEnv(gpa, "HOME") orelse return error.HomeNotFound;
    defer gpa.free(home);
    return std.fs.path.join(gpa, &.{ home, "NomadFS" });
}

pub const MountPeek = struct { mounted: bool, path: []const u8 };

/// Mount state without waiting: null while another command holds the
/// lock (a download, a browse), so the UI thread never blocks on one.
/// `path` points into `buf`.
pub fn mountPeek(buf: []u8) ?MountPeek {
    if (!g_mutex.tryLock()) return null;
    defer g_mutex.unlock();
    reapMountLocked();
    const path: []const u8 = if (g_webdav) |m| (m.at orelse m.url()) else if (g_mount) |job| job.path else return .{ .mounted = false, .path = "" };
    const n = @min(buf.len, path.len);
    @memcpy(buf[0..n], path[0..n]);
    return .{ .mounted = true, .path = buf[0..n] };
}

pub const MountArgs = struct { path: []const u8 };

/// `invoke("mount_start", { path })`: mounts every reachable device's
/// shares at `path` (created if missing), read-only; files download when
/// an app reads them. Returns once the kernel shows the mount.
pub fn mountStart(gpa: std.mem.Allocator, args: MountArgs) !void {
    if (!can_mount and !can_webdav) return error.MountUnsupported;
    if (!can_mount) return mountWebDav(args.path);
    g_mutex.lock();
    defer g_mutex.unlock();
    reapMountLocked();
    if (g_mount != null) return error.AlreadyMounted;
    const handle = g_node orelse return error.NotRunning;
    try fs.fuse.prepareMountpoint(gpa, args.path);
    const job = try startMountJob(handle, args.path);
    // From here the job is g_mount's: a failed mount is reaped, once.
    g_mount = job;
    fs.fuse.waitMounted(gpa, args.path, &job.done) catch |err| {
        // Still serving after the wait: leave it, it may yet appear.
        if (!job.done.load(.acquire)) return;
        reapMountLocked(); // frees `job`
        return err;
    };
}

/// The swarm folder writable, devices read only, over WebDAV. The server
/// starts under g_mutex; the system mounts it outside the lock, so other
/// commands go on meanwhile.
fn mountWebDav(path: []const u8) !void {
    const m = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        if (g_webdav != null or g_webdav_busy) return error.AlreadyMounted;
        const handle = g_node orelse return error.NotRunning;
        const m = try handle.node.startWebDav(nomadfs.heap.gpa, 0, null);
        g_webdav = m;
        g_webdav_busy = true;
        g_webdav_abandoned = false;
        break :blk m;
    };
    const attached = m.attach(path);
    const keep = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        g_webdav_busy = false;
        if (g_webdav_abandoned) {
            // Stopped meanwhile: g_webdav is already cleared.
            g_webdav_abandoned = false;
            break :blk false;
        }
        attached catch {
            g_webdav = null;
            break :blk false;
        };
        // For emergencyUnmount; a path too long for it is still mounted.
        if (setMountPath(m.at.?)) |_| g_mount_active.store(true, .release) else |_| {}
        break :blk true;
    };
    if (keep) return;
    m.stop(); // outside the lock: it may unmount
    try attached;
    return error.NotRunning;
}

/// Sets up the mount job and starts its serve thread; every step unwinds
/// on failure. Caller holds g_mutex.
fn startMountJob(handle: *mobile.NodeHandle, mount_path: []const u8) !*MountJob {
    const path = try setMountPath(mount_path);
    const job = try nomadfs.heap.gpa.create(MountJob);
    errdefer nomadfs.heap.gpa.destroy(job);
    job.* = .{
        .mount = if (can_mount) try handle.node.newMount(nomadfs.heap.gpa) else undefined,
        .thread = undefined,
        .path = path,
    };
    // Each failure below unwinds what the steps above set up.
    errdefer if (can_mount) job.mount.deinit();
    g_mount_active.store(true, .release);
    errdefer g_mount_active.store(false, .release);
    job.thread = try std.Thread.spawn(.{}, serveMount, .{job});
    return job;
}

fn serveMount(job: *MountJob) void {
    if (can_mount) {
        job.mount.serve(job.path) catch |err| {
            std.debug.print("mount at {s} failed: {any}\n", .{ job.path, err });
            job.failed.store(true, .release);
        };
    }
    job.done.store(true, .release);
}

/// Unmounts without taking any lock, for a signal handler about to end
/// the process: the kernel would otherwise keep a dead mount behind.
pub fn emergencyUnmount() void {
    if (!g_mount_active.load(.acquire)) return;
    // Unmounting a mount that already ended just fails; harmless here.
    const path = std.mem.sliceTo(&g_mount_path, 0);
    if (can_mount) fs.fuse.unmount(path) else nomadfs.webdav_mount.forceUnmount(path.ptr);
}

/// `invoke("mount_stop")`. The WebDAV volume is unmounted outside g_mutex,
/// with its server still serving so the system can finish writing.
pub fn mountStop() void {
    const m = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        // No WebDAV volume (FUSE, if any), or one still being mounted (the
        // mount call frees it): nothing comes back to unmount here.
        if (g_webdav == null or g_webdav_busy) {
            const left = stopMountLocked();
            std.debug.assert(left == null);
            return;
        }
        const m = g_webdav.?;
        g_mount_active.store(false, .release);
        g_webdav_busy = true;
        break :blk m;
    };
    m.detach();
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        g_webdav_busy = false;
        // Abandoned meanwhile (the node closing): g_webdav is cleared already.
        if (!g_webdav_abandoned) g_webdav = null;
        g_webdav_abandoned = false;
    }
    m.stop();
}

/// Stops the mount. The WebDAV server stops here, before the node it reads
/// can go; its volume is returned for the caller to unmount and free once
/// g_mutex is released (Mount.stop), or null. Caller holds g_mutex.
fn stopMountLocked() ?*nomadfs.webdav_mount.Mount {
    if (g_webdav) |m| {
        g_webdav = null;
        g_mount_active.store(false, .release);
        m.server.stop();
        if (!g_webdav_busy) return m;
        // The call running the command frees it when that returns.
        g_webdav_abandoned = true;
        return null;
    }
    const job = g_mount orelse return null;
    if (can_mount and !job.done.load(.acquire)) fs.fuse.unmount(job.path);
    // Unmounting makes the serve loop return.
    job.thread.join();
    freeMountJob(job);
    g_mount = null;
    return null;
}

/// Frees a job whose thread has ended on its own (unmounted from outside,
/// or failed to mount). Caller holds g_mutex.
fn reapMountLocked() void {
    const job = g_mount orelse return;
    if (!job.done.load(.acquire)) return;
    job.thread.join();
    freeMountJob(job);
    g_mount = null;
}

fn freeMountJob(job: *MountJob) void {
    g_mount_active.store(false, .release);
    if (can_mount) job.mount.deinit();
    nomadfs.heap.gpa.destroy(job);
}

pub const OpenPathArgs = struct { path: []const u8 };

/// `invoke("open_path", { path })`: shows a folder or file in the desktop's
/// file manager / default app (xdg-open).
pub fn openPath(gpa: std.mem.Allocator, args: OpenPathArgs) !void {
    if (!can_mount) {
        const open = open_folder orelse return error.Unsupported;
        // A drive letter alone ("Z:") is the current folder on that drive.
        const path = if (args.path.len == 2 and args.path[1] == ':')
            try std.fmt.allocPrintSentinel(gpa, "{s}\\", .{args.path}, 0)
        else
            try gpa.dupeZ(u8, args.path);
        defer gpa.free(path);
        return open(path);
    }
    const linux = std.os.linux;
    const programs = [_][:0]const u8{ "/usr/bin/xdg-open", "/bin/xdg-open", "/usr/local/bin/xdg-open" };
    const program = for (programs) |p| {
        if (linux.errno(linux.access(p.ptr, linux.X_OK)) == .SUCCESS) break p;
    } else return error.XdgOpenNotFound;
    const path = try gpa.dupeZ(u8, args.path);
    defer gpa.free(path);
    const argv = [_:null]?[*:0]const u8{ program.ptr, path.ptr };
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return error.ForkFailed;
    if (pid == 0) {
        // Double-fork: the grandchild is reparented to init (PID 1) and reaped
        // by the OS, while the intermediate child exits immediately so the
        // parent can reap it synchronously without leaving a zombie.
        const child2 = linux.fork();
        if (child2 == 0) {
            _ = linux.setsid();
            _ = linux.execve(program.ptr, &argv, envp);
            linux.exit(127);
        }
        linux.exit(if (linux.errno(child2) == .SUCCESS) 0 else 127);
    }
    var status: u32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
}

// ---- Joining devices ----

pub const JoinInfo = struct { nickname: []const u8, addresses: []const u8 };

/// `invoke("join_info", { config_path })`: this device's name and the
/// address other devices reach it at. (Never the swarm key: devices join
/// through one-time invites.)
pub fn joinInfo(gpa: std.mem.Allocator, args: ListArgs) !JoinInfo {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    return .{
        .nickname = try gpa.dupe(u8, config.node.nickname),
        .addresses = try myAddresses(gpa, config.network.port),
    };
}

// ---- Invites: join a device without showing the swarm key ----

const invite = nomadfs.device.invite;

var g_invite_adopted = false;

pub const InviteInfo = struct {
    /// "none", "waiting", "joined" or "expired".
    state: []const u8,
    code: []const u8,
    expires_in: u64,
    /// Who joined, once state is "joined".
    peer: []const u8,
    /// The code as a QR (SVG markup) while the invite is waiting, for
    /// another device's camera.
    qr_svg: []const u8,
};

/// `invite_create { config_path }`: opens a one-time invite (10 minutes,
/// one join) on the node port + 1 and returns its code. The code holds a
/// throwaway token, never the swarm key.
pub fn inviteCreate(gpa: std.mem.Allocator, args: ListArgs) !InviteInfo {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    var ip_buf: [16]u8 = undefined;
    const ip = primaryIp(&ip_buf) orelse return error.NoNetwork;
    const my_addr = try myAddresses(gpa, config.network.port);
    defer gpa.free(my_addr);

    g_mutex.lock();
    defer g_mutex.unlock();
    const handle = g_node orelse return error.NotRunning;
    g_invite_adopted = false;
    const st = try handle.node.membership.startInvite(ip, my_addr, nomadfs.nowSeconds());
    return inviteInfo(gpa, args.config_path, st);
}

/// `invite_status { config_path }`. When the invite has been used, the
/// joiner is trusted and remembered as a peer (once).
pub fn inviteStatus(gpa: std.mem.Allocator, args: ListArgs) !InviteInfo {
    const st = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        const handle = g_node orelse return .{ .state = "none", .code = "", .expires_in = 0, .peer = "", .qr_svg = "" };
        break :blk handle.node.membership.inviteStatus(nomadfs.nowSeconds());
    };
    return inviteInfo(gpa, args.config_path, st);
}

pub fn inviteCancel() void {
    g_mutex.lock();
    defer g_mutex.unlock();
    if (g_node) |handle| handle.node.membership.cancelInvite();
}

/// The page's view of the invite. The service trusted the joiner already;
/// its addresses are saved as bootstrap peers once (settings.rememberPeer).
fn inviteInfo(gpa: std.mem.Allocator, config_path: []const u8, st: Membership.InviteState) !InviteInfo {
    var peer: []const u8 = "";
    if (st.joined) |t| {
        peer = try gpa.dupe(u8, t.nicknameSlice());
        if (!g_invite_adopted) {
            g_invite_adopted = true;
            nomadfs.settings.rememberPeer(gpa, config_path, &t) catch |err| std.debug.print("invite: remembering the joiner's addresses failed: {any}\n", .{err});
        }
    }
    var qr_svg: []const u8 = "";
    if (st.state == .waiting) {
        var matrix = try nomadfs.device.qr.encode(gpa, st.code, .medium);
        defer matrix.deinit();
        qr_svg = try nomadfs.device.qr.renderSvg(gpa, matrix, 4);
    }
    return .{
        .state = @tagName(st.state),
        .code = try gpa.dupe(u8, st.code),
        .expires_in = st.expires_in,
        .peer = peer,
        .qr_svg = qr_svg,
    };
}

pub const InviteAcceptArgs = struct { config_path: []const u8, code: []const u8 };

/// `invite_accept { config_path, code }`: joins the inviting device's
/// swarm through the one-time exchange (settings.joinSwarm: trusts it,
/// saves the swarm key and its address) and restarts the node on them.
pub fn inviteAccept(gpa: std.mem.Allocator, args: InviteAcceptArgs) ![]const u8 {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    const my_addr = try myAddresses(gpa, config.network.port);
    defer gpa.free(my_addr);

    // The node restarts on the new key anyway; closed meanwhile, the
    // exchange holds no lock other commands need.
    const was_running = isRunning();
    if (was_running) nodeClose();
    defer if (was_running) nodeOpen(gpa, .{ .config_path = args.config_path }) catch |err|
        std.debug.print("invite: restarting the node failed: {any}\n", .{err});

    var membership = try Membership.open(gpa, config);
    defer membership.close();
    const joined = try nomadfs.settings.joinSwarm(gpa, args.config_path, &membership, args.code, my_addr, nomadfs.nowSeconds());
    return gpa.dupe(u8, joined.inviter.nicknameSlice());
}

// ---- Swarm key rotation ----

/// Saves keys trusted devices send and restarts the node on them.
var g_rotation: nomadfs.key_rotation.Adopter = .{ .restart = .{ .restartFn = restartNode } };

fn restartNode(_: ?*anyopaque, config_path: []const u8) void {
    nodeClose();
    nodeOpen(nomadfs.heap.gpa, .{ .config_path = config_path }) catch |err|
        std.debug.print("rotation: restart failed: {any}\n", .{err});
}

pub const RotationEntry = struct { name: []const u8, status: []const u8 };

/// `swarm_rotate_key { config_path }`: a fresh swarm key for every trusted
/// device that can be reached now; this device adopts it and restarts.
/// Devices that aren't paired, or are offline, keep the old key and are
/// listed so they can be invited again.
pub fn swarmRotateKey(gpa: std.mem.Allocator, args: ListArgs) ![]RotationEntry {
    const report = blk: {
        g_mutex.lock();
        defer g_mutex.unlock();
        const handle = g_node orelse return error.NotRunning;
        break :blk try nomadfs.key_rotation.rotate(gpa, args.config_path, &handle.node);
    };
    nodeClose();
    try nodeOpen(gpa, .{ .config_path = args.config_path });

    const out = try gpa.alloc(RotationEntry, report.len);
    for (report, out) |r, *o| o.* = .{ .name = r.name, .status = @tagName(r.status) };
    return out;
}

pub const NicknameArgs = struct { config_path: []const u8, nickname: []const u8 };

/// `invoke("set_nickname", { config_path, nickname })`: how other devices
/// list this one. Takes effect on the next node start.
pub fn setNickname(gpa: std.mem.Allocator, args: NicknameArgs) !void {
    try config_file.setNickname(gpa, args.config_path, args.nickname);
}

fn primaryIp(buf: *[16]u8) ?[]const u8 {
    return nomadfs.device.invite.lanAddress(buf);
}

/// Every address this device is reachable at (Membership.advertised).
fn myAddresses(gpa: std.mem.Allocator, port: u16) ![]u8 {
    var buf: [nomadfs.device.pairing.max_addresses_len]u8 = undefined;
    return gpa.dupe(u8, Membership.advertised(&buf, port));
}

const testing = std.testing;

test "commands: node put/get text round trip" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = "/tmp/nomadfs-gui-test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().createDirPath(io, dir ++ "/keys");
    try std.Io.Dir.cwd().createDirPath(io, dir ++ "/data");

    var conf_buf: [512]u8 = undefined;
    const conf_path = try std.fmt.bufPrint(&conf_buf, "{s}/nomadfs.conf", .{dir});
    // A self-contained config: no peers, writes stay local.
    var file = try std.Io.Dir.cwd().createFile(io, conf_path, .{ .truncate = true });
    defer file.close(io);
    var text_buf: [512]u8 = undefined;
    const conf = try std.fmt.bufPrint(&text_buf,
        \\[node]
        \\nickname = "gui-test"
        \\swarm_key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        \\key_path = "{s}/keys/node.key"
        \\[storage]
        \\enabled = true
        \\storage_path = "{s}/data"
        \\write_quorum = 0
        \\[network]
        \\port = 14799
        \\upnp_enabled = false
        \\enable_mdns = false
        \\
    , .{ dir, dir });
    try file.writePositionalAll(io, conf, 0);

    var gpa = try testing.allocator.create(std.heap.DebugAllocator(.{}));
    defer testing.allocator.destroy(gpa);
    gpa.* = .{ .backing_allocator = std.heap.page_allocator };
    defer std.testing.expect(gpa.deinit() == .ok) catch {};
    const alloc = gpa.allocator();

    try nodeOpen(alloc, .{ .config_path = conf_path });
    try testing.expect(isRunning());
    defer nodeClose();

    // Listener settle so the DHT's ping path doesn't race teardown.
    nomadfs.sync.sleep(200 * std.time.ns_per_ms);

    const text = "NomadFS GUI smoke: hello world!\r\n";
    const cid = try putText(alloc, .{ .text = text });
    defer alloc.free(cid);
    try testing.expectEqual(@as(usize, 64), cid.len);

    const fetched = try getText(alloc, .{ .cid = cid });
    defer alloc.free(fetched);
    try testing.expectEqualStrings(text, fetched);

    // The WebDAV card changes a running node without touching its mount.
    var probe = try nomadfs.net.compat.listenLoopback(0);
    const webdav_port = probe.inner.socket.address.getPort();
    probe.deinit();
    try webDavSet(alloc, .{ .config_path = conf_path, .port = webdav_port, .user = "reader", .password = "secret" });
    {
        const info = try webDavInfo(alloc, .{ .config_path = conf_path });
        defer alloc.free(info.user);
        defer alloc.free(info.address);
        try testing.expect(info.running and info.password_set);
        try testing.expectEqual(webdav_port, info.port);
        try testing.expect(std.mem.endsWith(u8, info.address, "/Swarm/"));
        try testing.expect(std.mem.indexOf(u8, info.address, "secret") == null);
    }
    // The opt-in is saved and applied to the running server immediately.
    try testing.expect(!g_node.?.node.webdav_service.?.server.login.allow_other_users);
    try webDavSet(alloc, .{ .config_path = conf_path, .port = webdav_port, .user = "reader", .allow_other_users = true });
    try testing.expect(g_node.?.node.webdav_service.?.server.login.allow_other_users);
    {
        const info = try webDavInfo(alloc, .{ .config_path = conf_path });
        defer alloc.free(info.user);
        defer alloc.free(info.address);
        try testing.expect(info.allow_other_users and info.password_set);
    }
    // Runtime controls preserve the saved port and credentials.
    webDavStop();
    try testing.expect(g_node.?.node.webdav_service == null);
    {
        const info = try webDavInfo(alloc, .{ .config_path = conf_path });
        defer alloc.free(info.user);
        defer alloc.free(info.address);
        try testing.expect(!info.running and info.password_set);
        try testing.expectEqual(webdav_port, info.port);
    }
    try webDavStart(alloc, .{ .config_path = conf_path });
    try testing.expect(g_node.?.node.webdav_service != null);
    // Start is idempotent, Restart binds the saved port again.
    try webDavStart(alloc, .{ .config_path = conf_path });
    try webDavRestart(alloc, .{ .config_path = conf_path });
    try testing.expectEqual(webdav_port, g_node.?.node.webdav_service.?.server.port);
    var busy = try nomadfs.net.compat.listenLoopback(0);
    defer busy.deinit();
    const busy_port = busy.inner.socket.address.getPort();
    try testing.expectError(error.AddressInUse, webDavSet(alloc, .{ .config_path = conf_path, .port = busy_port, .user = "reader" }));
    try testing.expectEqual(webdav_port, g_node.?.node.webdav_service.?.server.port);
    {
        var saved = try config_mod.parseConfig(alloc, conf_path);
        defer saved.deinit(alloc);
        try testing.expectEqual(webdav_port, saved.webdav.port);
        try testing.expect(saved.webdav.hasLogin());
        try testing.expect(saved.webdav.allow_other_users);
    }
    webDavStop();
    // A failed Save while stopped must not restart the previous server.
    try testing.expectError(error.AddressInUse, webDavSet(alloc, .{ .config_path = conf_path, .port = busy_port, .user = "reader" }));
    try testing.expect(g_node.?.node.webdav_service == null);
    try webDavStart(alloc, .{ .config_path = conf_path });
    // Blank leaves the saved hash alone, invalid settings leave it running.
    try webDavSet(alloc, .{ .config_path = conf_path, .port = webdav_port, .user = "reader" });
    try testing.expectError(error.InvalidWebDavUser, webDavSet(alloc, .{ .config_path = conf_path, .port = webdav_port, .user = "bad:user" }));
    try testing.expect(g_node.?.node.webdav_service != null);
    // Stop is for this run: reopening the node serves the saved port again.
    webDavStop();
    nodeClose();
    try nodeOpen(alloc, .{ .config_path = conf_path });
    nomadfs.sync.sleep(200 * std.time.ns_per_ms);
    try testing.expectEqual(webdav_port, g_node.?.node.webdav_service.?.server.port);
    try webDavSet(alloc, .{ .config_path = conf_path, .port = webdav_port, .user = "", .clear_password = true });
    try testing.expect(!g_node.?.node.webdav_service.?.server.login.hasLogin());
    try webDavSet(alloc, .{ .config_path = conf_path, .port = 0, .user = "" });
    try testing.expect(g_node.?.node.webdav_service == null);
}

test "commands: ensureConfig sets private permissions on dir and file" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const test_dir = "/tmp/nomadfs-gui-test-perms";
    std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    const alloc = testing.allocator;
    const conf_path = try std.fs.path.join(alloc, &.{ test_dir, "nomadfs.conf" });
    defer alloc.free(conf_path);

    try createConfig(alloc, io, test_dir, conf_path);

    if (builtin.os.tag == .linux) {
        // Verify dir permissions: 0700
        var dir = try std.Io.Dir.cwd().openDir(io, test_dir, .{});
        defer dir.close(io);
        const dir_stat = try dir.stat(io);
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), @intFromEnum(dir_stat.permissions) & 0o777);

        // Verify config permissions: 0600
        var file = try std.Io.Dir.cwd().openFile(io, conf_path, .{});
        defer file.close(io);
        const file_stat = try file.stat(io);
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), @intFromEnum(file_stat.permissions) & 0o777);
    }
}

test "commands: remote device fields populate trust, label and mount_name" {
    const gpa = testing.allocator;
    const peer = NodeID{ .bytes = [_]u8{0x12} ** 32 };
    const dev_id = NodeID{ .bytes = [_]u8{0x34} ** 32 };

    var fp_buf: [19]u8 = undefined;
    const fp_str = Identity.formatFingerprint(dev_id.bytes[0..8].*, &fp_buf);

    const dev = RemoteDevice{
        .peer = try hexAlloc(gpa, &peer.bytes),
        .nickname = try gpa.dupe(u8, "Alpha"),
        .shares = try gpa.alloc(RemoteShare, 0),
        .device_id = try hexAlloc(gpa, &dev_id.bytes),
        .fingerprint = try gpa.dupe(u8, fp_str),
        .trusted = false,
        .label = try gpa.dupe(u8, ""),
        .mount_name = try gpa.dupe(u8, "Alpha-34343434"),
    };
    defer {
        gpa.free(dev.peer);
        gpa.free(dev.nickname);
        gpa.free(dev.shares);
        gpa.free(dev.device_id);
        gpa.free(dev.fingerprint);
        gpa.free(dev.label);
        gpa.free(dev.mount_name);
    }

    try testing.expect(!dev.trusted);
    try testing.expectEqualStrings("", dev.label);
    try testing.expectEqualStrings("Alpha-34343434", dev.mount_name);
    try testing.expectEqualStrings("3434-3434-3434-3434", dev.fingerprint);
}

// ---- About ----

// ---- Read cache ----

pub const CacheInfo = nomadfs.settings.CacheInfo;

pub const CacheLimitArgs = struct { config_path: []const u8, limit_mb: u64 };

/// `invoke("cache_info", { config_path })`: the read cache's size and limit.
pub fn cacheInfo(gpa: std.mem.Allocator, args: ListArgs) !CacheInfo {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    g_mutex.lock();
    defer g_mutex.unlock();
    return nomadfs.settings.cacheInfo(gpa, config, runningNode());
}

/// `invoke("cache_clear", { config_path })`: empties the read cache and
/// returns the bytes freed. Blocks this device keeps are not touched.
pub fn cacheClear(gpa: std.mem.Allocator, args: ListArgs) !u64 {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);
    if (mediaAcquire()) |handle| {
        defer mediaRelease();
        return nomadfs.settings.cacheClear(gpa, config, &handle.node);
    }
    // No node: none may start on the store meanwhile.
    g_mutex.lock();
    defer g_mutex.unlock();
    return nomadfs.settings.cacheClear(gpa, config, runningNode());
}

/// `invoke("cache_set_limit", { config_path, limit_mb })`: saves `cache_mb`
/// and applies it to the running node at once (0 = no limit).
pub fn cacheSetLimit(gpa: std.mem.Allocator, args: CacheLimitArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    try nomadfs.settings.cacheLimit(gpa, args.config_path, runningNode(), args.limit_mb);
}

pub const AboutInfo = struct {
    // Versions and how this build was made.
    nomadfs: []const u8,
    oriel: []const u8,
    zig: []const u8,
    commit: []const u8,
    mode: []const u8,
    platform: []const u8,
    /// Wayland or X11 on Linux desktops, "" elsewhere.
    session: []const u8,
    /// The running app (the AppImage when it runs from one); size 0 if unknown.
    app_path: []const u8,
    app_size: u64,
    // This device.
    running: bool,
    nickname: []const u8,
    fingerprint: []const u8,
    node_id: []const u8,
    port: u16,
    addresses: []const u8,
    devices_connected: usize,
    devices_trusted: usize,
    // Where its files are.
    config_path: []const u8,
    data_path: []const u8,
    data_size: u64,
    data_files: u64,
};

/// `about_info { config_path }`: what the About section shows.
pub fn aboutInfo(gpa: std.mem.Allocator, args: ListArgs, about: anytype) !AboutInfo {
    var config = config_mod.parseConfig(gpa, args.config_path) catch return error.ConfigInvalid;
    defer config.deinit(gpa);

    var paths = try DevicePaths.resolve(gpa, config.node.key_path);
    defer paths.deinit(gpa);
    const identity = try Identity.loadOrCreate(paths.identity);
    var fp_buf: [19]u8 = undefined;
    const fingerprint = Identity.formatFingerprint(identity.fingerprint(), &fp_buf);
    var store = try TrustStore.load(gpa, paths.trust, identity.seed());
    defer store.deinit();

    var running = false;
    var node_id: []const u8 = "";
    var connected: usize = 0;
    {
        g_mutex.lock();
        defer g_mutex.unlock();
        if (g_node) |handle| {
            running = true;
            node_id = try hexAlloc(gpa, &handle.node.connection_manager.node_id.bytes);
            const peers = fs.remote.knownPeers(handle.node.block_manager, gpa) catch &.{};
            connected = peers.len;
            gpa.free(peers);
        }
    }

    var data_size: u64 = 0;
    var data_files: u64 = 0;
    dirUsage(config.storage.storage_path, &data_size, &data_files);

    const app = appFile(gpa);
    return .{
        .nomadfs = about.version,
        .oriel = about.oriel_version,
        .zig = builtin.zig_version_string,
        .commit = about.commit,
        .mode = @tagName(builtin.mode),
        .platform = try std.fmt.allocPrint(gpa, "{s} {s}", .{ if (builtin.abi.isAndroid()) "Android" else @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) }),
        .session = sessionType(),
        .app_path = app.path,
        .app_size = app.size,
        .running = running,
        .nickname = try gpa.dupe(u8, config.node.nickname),
        .fingerprint = try gpa.dupe(u8, fingerprint),
        .node_id = node_id,
        .port = config.network.port,
        .addresses = try myAddresses(gpa, config.network.port),
        .devices_connected = connected,
        .devices_trusted = store.list().len,
        .config_path = try gpa.dupe(u8, args.config_path),
        .data_path = try gpa.dupe(u8, config.storage.storage_path),
        .data_size = data_size,
        .data_files = data_files,
    };
}

fn sessionType() []const u8 {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return "";
    const t = std.c.getenv("XDG_SESSION_TYPE") orelse return "";
    return std.mem.span(t);
}

/// The file the app runs from: the AppImage when it runs from one.
fn appFile(gpa: std.mem.Allocator) struct { path: []const u8, size: u64 } {
    if (builtin.abi.isAndroid()) return .{ .path = "", .size = 0 };
    const io = std.Io.Threaded.global_single_threaded.io();
    var path: []const u8 = "";
    if (builtin.os.tag == .linux) {
        if (std.c.getenv("APPIMAGE")) |p| {
            path = gpa.dupe(u8, std.mem.span(p)) catch "";
        } else {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = std.os.linux.readlink("/proc/self/exe", &buf, buf.len);
            if (std.os.linux.errno(n) == .SUCCESS) path = gpa.dupe(u8, buf[0..n]) catch "";
        }
    }
    if (path.len == 0) return .{ .path = "", .size = 0 };
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{ .path = path, .size = 0 };
    return .{ .path = path, .size = st.size };
}

/// Bytes and files under `path` (stops counting after 500 000 entries).
fn dirUsage(path: []const u8, size: *u64, files: *u64) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(nomadfs.heap.gpa) catch return;
    defer walker.deinit();
    var seen: u64 = 0;
    while (walker.next(io) catch null) |entry| {
        seen += 1;
        if (seen > 500_000) break;
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        size.* += st.size;
        files.* += 1;
    }
}

fn acceptsCopiesForIdentity(policy: *nomadfs.device.policy.Policy, identity: Identity) bool {
    return policy.acceptsCopies(nomadfs.net.id.DeviceID.fromPublicKey(identity.publicKey()));
}

test "commands: backup acceptance follows this device identity" {
    const allocator = std.testing.allocator;
    const identity = try Identity.fromSeed([_]u8{0x6a} ** 32);
    const other = try Identity.fromSeed([_]u8{0x6b} ** 32);
    const policy = try nomadfs.device.policy.Policy.load(allocator, "test_gui_identity.policy");
    defer policy.destroy();
    var trust = try TrustStore.load(allocator, "test_gui_identity.trust", null);
    defer trust.deinit();
    const self_id = nomadfs.net.id.DeviceID.fromPublicKey(identity.publicKey());
    const record = try nomadfs.device.policy.sign(identity, .accepts, self_id, 0, 1);
    _ = try policy.apply(record, &trust, self_id, 1);
    try std.testing.expect(!acceptsCopiesForIdentity(policy, identity));
    try std.testing.expect(acceptsCopiesForIdentity(policy, other));
}

pub const WebDavInfo = struct {
    port: u16,
    user: []const u8,
    password_set: bool,
    allow_other_users: bool,
    running: bool,
    address: []const u8,
};
pub const WebDavArgs = struct {
    config_path: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8 = "",
    clear_password: bool = false,
    allow_other_users: bool = false,
};

pub fn webDavInfo(gpa: std.mem.Allocator, args: ListArgs) !WebDavInfo {
    g_mutex.lock();
    defer g_mutex.unlock();
    var cfg = try config_mod.parseConfig(gpa, args.config_path);
    defer cfg.deinit(gpa);
    const service = if (runningNode()) |n| n.webdav_service else null;
    const user = try gpa.dupe(u8, cfg.webdav.user);
    errdefer gpa.free(user);
    return .{
        .port = cfg.webdav.port,
        .user = user,
        .password_set = cfg.webdav.hasLogin(),
        .allow_other_users = cfg.webdav.allow_other_users,
        .running = service != null,
        .address = if (service) |m| try std.fmt.allocPrint(gpa, "{s}Swarm/", .{m.url()}) else try gpa.dupe(u8, ""),
    };
}

pub fn webDavSet(gpa: std.mem.Allocator, args: WebDavArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    var cfg = try config_mod.parseConfig(gpa, args.config_path);
    defer cfg.deinit(gpa);
    var value = cfg.webdav;
    value.port = args.port;
    value.allow_other_users = args.allow_other_users;
    var hash_buf: [106]u8 = undefined;
    if (args.clear_password) {
        value.user = "";
        value.password_hash = "";
    } else {
        value.user = args.user;
        if (args.password.len > 0) value.password_hash = try nomadfs.webdav_login.hash(gpa, args.password, &hash_buf);
    }
    try nomadfs.webdav_login.validate(value);
    const was_running = if (runningNode()) |n| n.webdav_service != null else false;
    // Apply first: a port already in use must not be saved as working.
    if (runningNode()) |n| {
        n.configureWebDav(value) catch |err| {
            if (was_running) n.configureWebDav(cfg.webdav) catch {};
            return err;
        };
    } else if (value.port != 0) {
        // Saving while the node is stopped still checks the requested port.
        var listener = try nomadfs.net.compat.listenLoopbackExclusive(value.port);
        listener.deinit();
    }
    config_file.setWebDav(gpa, args.config_path, value) catch |err| {
        if (runningNode()) |n| {
            n.stopWebDavService();
            if (was_running) n.configureWebDav(cfg.webdav) catch {};
        }
        return err;
    };
}

/// Stop is session-only; the saved port still means serve at node startup.
pub fn webDavStop() void {
    g_mutex.lock();
    defer g_mutex.unlock();
    if (runningNode()) |n| n.stopWebDavService();
}

pub fn webDavStart(gpa: std.mem.Allocator, args: ListArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const n = runningNode() orelse return error.NodeNotRunning;
    if (n.webdav_service != null) return;
    try startSavedWebDav(gpa, args.config_path, n);
}

pub fn webDavRestart(gpa: std.mem.Allocator, args: ListArgs) !void {
    g_mutex.lock();
    defer g_mutex.unlock();
    const n = runningNode() orelse return error.NodeNotRunning;
    try startSavedWebDav(gpa, args.config_path, n);
}

fn startSavedWebDav(gpa: std.mem.Allocator, path: []const u8, n: *nomadfs.Node) !void {
    var cfg = try config_mod.parseConfig(gpa, path);
    defer cfg.deinit(gpa);
    if (cfg.webdav.port == 0) return error.WebDavPortNotConfigured;
    try n.configureWebDav(cfg.webdav);
}

test "commands: saving WebDAV while node is stopped refuses a busy port without writing" {
    const a = testing.allocator;
    const io = std.testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "nickname = test\nswarm_key = " ++ "ab" ** 32 ++ "\nstorage_path = /tmp/unused-webdav-test\nport = 14701\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = original });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(a, &.{ dir, "config" });
    defer a.free(path);
    var busy = try nomadfs.net.compat.listenLoopback(0);
    defer busy.deinit();
    const port = busy.inner.socket.address.getPort();
    // The old frontend refresh race sent an empty user with a password;
    // validation rejects it before a [webdav] section can be written.
    try testing.expectError(error.InvalidWebDavUser, webDavSet(a, .{ .config_path = path, .port = port, .user = "", .password = "secret" }));
    try testing.expectError(error.AddressInUse, webDavSet(a, .{ .config_path = path, .port = port, .user = "" }));
    const after = try tmp.dir.readFileAlloc(io, "config", a, .limited(4096));
    defer a.free(after);
    try testing.expectEqualStrings(original, after);
}
