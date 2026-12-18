//! The running node: wires storage, folders, devices, the cluster and the
//! network together, owns their lifecycles, and is the service API the CLI,
//! the app and the mobile API call (directly or through settings.zig).
const builtin = @import("builtin");
const webdav = @import("webdav.zig");
const webdav_mount = @import("webdav_mount.zig");
const swarm_api = @import("swarm_api.zig");
const can_mount = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const std = @import("std");
const config = @import("config.zig");
const net = @import("net/mod.zig");
const storage = @import("storage/mod.zig");
const device = @import("device/mod.zig");
const fs = @import("fs/mod.zig");
const codec = @import("codec/mod.zig");

// A manifest the folder keeps must fit in a SWARM reply.
comptime {
    std.debug.assert(fs.manifest.max_bytes <= net.discovery.rpc.max_swarm_len);
}
const cluster = @import("cluster/mod.zig");
const offsite_worker = @import("cluster/offsite_worker.zig");
const backup_service = @import("backup/service.zig");
const sync = @import("sync.zig");
const node_info = @import("node_info.zig");
const version = node_info.version;
const nowSeconds = node_info.nowSeconds;

const ConnectionManager = net.transport.manager.ConnectionManager;
const DiscoveryNode = net.discovery.Node;
const HashRing = cluster.ring.HashRing;

pub const Node = struct {
    webdav_service: ?*webdav_mount.Mount = null,
    offsite: ?*offsite_worker.Worker = null,
    /// Held to use or replace `offsite`: the targets change while the node
    /// runs (`setBackupTargets`), from a command or the local API's thread.
    offsite_mutex: sync.Mutex = .{},
    /// `listen` ran: targets set from now on get their uploader at once.
    offsite_hosted: bool = false,
    /// The file this node's configuration was read from, when the host said
    /// (`rememberConfig`): what `reloadBackupTargets` reads again.
    config_path: ?[]u8 = null,
    /// What the offsite worker backs up: the swarm folder, described by fs.
    offsite_source: @import("fs/offsite.zig").Source = undefined,
    /// Swarm backup is on (settings change it while the node runs); deep
    /// backup is kept by `info_provider`, which reports it.
    swarm_backup: std.atomic.Value(bool) = .init(false),
    allocator: std.mem.Allocator,
    connection_manager: *ConnectionManager,
    store: ?*storage.engine.StorageEngine,
    discovery_node: *DiscoveryNode,
    block_manager: *cluster.BlockManager,
    ring: *HashRing,
    device_paths: device.paths.Paths,
    backup_import: ?*fs.BackupImport,
    /// device/paths.zig lockNode: held until deinit's end.
    lock: std.Io.File,
    device_identity: device.identity.Identity,
    trust_store: *device.trust.Store,
    /// Folders this device shares; null without block storage.
    shares: ?*fs.ShareIndex,
    /// Keeps members' folders marked for backup on a swarm backup device.
    /// The swarm-wide settings every device agrees on (copies, who accepts).
    policy: *device.policy.Policy,
    /// This device's membership: tickets, invites, trusting and revoking,
    /// the one service every front end uses (device/membership.zig).
    membership: *device.membership.Membership,
    membership_nickname: []u8,
    /// Copies what this device keeps (cluster/keeper.zig); null without a store.
    keeper: ?*cluster.keeper.Keeper = null,
    /// The swarm-wide folder every device reads and writes; null without
    /// block storage.
    swarm: ?*fs.SwarmFolder,
    /// The notes service over the swarm folder: the one every front end
    /// uses. Its pins are this device's (`<storage_path>.notes-pinned`).
    /// Null with the swarm folder.
    notes: ?*fs.notes.Notes,
    /// The photos timeline over the swarm folder: the one every front end
    /// shows (`photosIndex`, `photosPage`). Null with the swarm folder.
    photos: ?*fs.photos.Timeline,
    /// Thumbnails of the swarm folder's pictures (`thumbnail`,
    /// `thumbRead`), kept in `<storage_path>.thumbs`. Null with the swarm
    /// folder, or when that folder couldn't be opened (the node runs
    /// without thumbnails).
    thumbs: ?*fs.Thumbs,
    /// Files front ends send in pieces (the app's page), staged in
    /// `<storage_path>.uploads` until they go into the swarm folder. Null
    /// with the swarm folder.
    uploads: ?*fs.uploads.Uploads = null,
    /// The local swarm API other programs of this user use (Locket,
    /// `nomadfs swarm`): swarm_api.zig. Null without the swarm folder, or
    /// when it couldn't start (the node runs without it).
    swarm_api: ?*swarm_api.Server = null,
    /// Fetches ahead of reads of other devices' files (the mount, the app's
    /// previews, the swarm folder); null without block storage.
    read_ahead: ?*fs.ReadAhead,
    bootstrap_thread: ?std.Thread = null,
    discovery_status_mutex: sync.Mutex = .{},
    discovery_status: DiscoveryStatus = .{},
    /// Sorts blocks stored before the read cache existed, once (sortLegacyCache).
    cache_thread: ?std.Thread = null,
    cache_running: std.atomic.Value(bool) = .init(false),
    gc_missing_share_roots: std.atomic.Value(bool) = .init(false),
    gc_waiting_for_sync: std.atomic.Value(bool) = .init(false),
    bootstrap_running: *std.atomic.Value(bool),
    /// Devices met before, with all their addresses; re-dialed to rejoin
    /// the swarm from any network (Tailscale away from home). Used only by
    /// the bootstrap thread.
    known_peers: *net.discovery.known_peers.KnownPeers,
    /// Answers GET_NODE_INFO.
    info_provider: *InfoProvider,
    /// When to try an unreachable known device again (ms), and how many
    /// tries failed in a row. Bootstrap thread only.
    redial: std.AutoHashMapUnmanaged(net.id.NodeID, Redial) = .empty,
    /// When this device lost its last anchor (monotonic ms), or null while
    /// one answers. Only the maintenance loop touches it.
    cut_off_since_ms: ?i64 = null,

    pub fn init(allocator: std.mem.Allocator, cfg: config.Config) !Node {
        net.compat.initNetwork();
        // First: nothing is opened or written while another node runs here.
        const lock = try device.paths.lockNode(allocator, cfg.node.key_path);
        errdefer lock.close(std.Io.Threaded.global_single_threaded.io());
        const connection_manager = try allocator.create(ConnectionManager);
        errdefer allocator.destroy(connection_manager);
        connection_manager.* = try ConnectionManager.init(allocator, cfg.network.transport, cfg.node.key_path);
        errdefer connection_manager.deinit();
        var store: ?*storage.engine.StorageEngine = null;
        if (cfg.storage.enabled) {
            const s = try allocator.create(storage.engine.StorageEngine);
            errdefer allocator.destroy(s);
            s.* = try storage.engine.StorageEngine.init(allocator, cfg.storage.storage_path);
            store = s;
        }
        errdefer if (store) |s| {
            s.deinit();
            allocator.destroy(s);
        };
        if (store) |s| if (cfg.storage.quota_mb > 0) {
            try s.setQuota(cfg.storage.quota_mb * 1024 * 1024);
        };
        if (store) |s| try s.setCacheLimit(if (cfg.storage.cache_mb == 0) null else cfg.storage.cache_mb * 1024 * 1024);

        const discovery_node = try allocator.create(DiscoveryNode);
        discovery_node.* = DiscoveryNode.init(
            allocator,
            connection_manager,
            cfg.node.swarm_key,
        );
        errdefer {
            discovery_node.deinit();
            allocator.destroy(discovery_node);
        }

        // Serve our blocks to peers repairing from us.
        discovery_node.block_store = store;
        discovery_node.nickname = cfg.node.nickname;
        discovery_node.swarm_epoch = cfg.node.swarm_epoch;
        // What every PING and PONG says about this device (rpc.Roles).
        discovery_node.setRole(net.discovery.rpc.Roles.swarm_backup, cfg.storage.swarm_backup);
        discovery_node.setRole(net.discovery.rpc.Roles.deep_backup, cfg.storage.deep_backup);
        discovery_node.setRole(net.discovery.rpc.Roles.metered, !net.local_addrs.onUnmeteredNetwork());
        discovery_node.setRole(net.discovery.rpc.Roles.accepts_copies, cfg.storage.accept_copies);

        var shares: ?*fs.ShareIndex = null;
        if (store) |s| {
            const index = try fs.ShareIndex.create(allocator, std.Io.Threaded.global_single_threaded.io(), s);
            shares = index;
            discovery_node.share_source = index.source();
        }
        errdefer if (shares) |index| index.destroy();
        if (shares) |index| {
            // A folder that cannot be read is reported, not fatal: the node
            // still serves everything else.
            for (cfg.shares) |share| {
                std.debug.print("Sharing '{s}' from {s} (indexing in the background)\n", .{ share.name, share.path });
                index.register(share.name, share.path) catch |err| {
                    std.debug.print("Share '{s}' unavailable: {any}\n", .{ share.name, err });
                };
            }
            if (cfg.shares.len > 0) try index.start();
            for (cfg.backup_shares) |name| try index.setBackup(name, true);
        }

        // Register DHT serve loop for new connections
        connection_manager.setConnectionHandler(discovery_node, DiscoveryNode.serve);
        connection_manager.setDiscoveryHandler(discovery_node, DiscoveryNode.onDiscovery);

        const block_manager = try cluster.BlockManager.init(allocator, .{
            .network = connection_manager,
            .dht = discovery_node,
            .storage = store,
            .quorum = .{ .W = cfg.storage.write_quorum },
        });
        errdefer block_manager.deinit();

        // Read-ahead comes before the swarm folder, which points at it: the
        // errdefers run in reverse, so the folder is destroyed first.
        var read_ahead: ?*fs.ReadAhead = null;
        if (store) |s| {
            read_ahead = try fs.ReadAhead.create(allocator, block_manager, s);
        }
        errdefer if (read_ahead) |ra| ra.destroy();

        // Declared before the swarm folder: freed after it (errdefers run in
        // reverse), once its thread, which runs the import, has stopped.
        var backup_import: ?*fs.BackupImport = null;
        errdefer if (backup_import) |b| b.destroy();

        // Declared before the swarm folder too: its hooks run on the folder's
        // thread, which stops first.
        var notes: ?*fs.notes.Notes = null;
        errdefer if (notes) |n| {
            n.deinit();
            allocator.destroy(n);
        };

        var swarm: ?*fs.SwarmFolder = null;
        if (store) |s| {
            const manifest_path = try std.fmt.allocPrint(allocator, "{s}.swarm.json", .{cfg.storage.storage_path});
            defer allocator.free(manifest_path);
            const folder = try fs.SwarmFolder.create(allocator, std.Io.Threaded.global_single_threaded.io(), s, connection_manager.node_id, cfg.node.nickname, manifest_path);
            // Set before start(): the sync thread reads it.
            folder.read_ahead = read_ahead;
            discovery_node.swarm_source = folder.source();
            // Shares marked for backup go into the swarm folder, under this
            // device's name (fs/backup_import.zig).
            if (shares) |index| {
                const imported_path = try std.fmt.allocPrint(allocator, "{s}.backup-imported", .{cfg.storage.storage_path});
                defer allocator.free(imported_path);
                const imp = fs.BackupImport.create(allocator, std.Io.Threaded.global_single_threaded.io(), folder, index, s, cfg.node.nickname, imported_path, net.local_addrs.onUnmeteredNetwork) catch |err| {
                    folder.destroy(); // not `swarm` yet: its errdefer won't
                    return err;
                };
                backup_import = imp;
                folder.addAfterSyncHook(imp.hook()) catch |err| std.debug.print("backup: import hook not added: {any}\n", .{err});
            }
            // The notes service: it hears of sync rounds (renames this
            // device's legacy notes, tells the app when notes changed).
            const pins_path = try std.fmt.allocPrint(allocator, "{s}.notes-pinned", .{cfg.storage.storage_path});
            defer allocator.free(pins_path);
            const service = allocator.create(fs.notes.Notes) catch |err| {
                folder.destroy();
                return err;
            };
            service.* = fs.notes.Notes.init(allocator, folder, pins_path) catch |err| {
                allocator.destroy(service);
                folder.destroy();
                return err;
            };
            notes = service;
            service.attach() catch |err| std.debug.print("notes: not hooked into the swarm folder: {any}\n", .{err});
            folder.start(block_manager) catch |err| std.debug.print("swarm: sync thread not started: {any}\n", .{err});
            if (cfg.storage.swarm_backup) folder.setBackup(true) catch |err| std.debug.print("swarm backup: not started: {any}\n", .{err});
            swarm = folder;
        }
        errdefer if (swarm) |f| f.destroy();
        // After the folder it reads: freed before it.
        const photos: ?*fs.photos.Timeline = if (swarm) |folder| try fs.photos.Timeline.create(allocator, folder) else null;
        errdefer if (photos) |p| p.destroy();
        // Thumbnails of the folder's pictures: read by the timeline (what
        // it knows of each item's), so freed after it and before the folder.
        var thumbs: ?*fs.Thumbs = null;
        if (swarm) |folder| {
            const thumbs_path = try std.fmt.allocPrint(allocator, "{s}.thumbs", .{cfg.storage.storage_path});
            defer allocator.free(thumbs_path);
            thumbs = fs.Thumbs.create(allocator, std.Io.Threaded.global_single_threaded.io(), store.?, folder, thumbs_path, .{
                .cache_limit = cfg.storage.thumbs_cache_mb *| (1024 * 1024),
                .prefer_local = cfg.storage.thumbs_prefer_local,
            }) catch |err| blk: {
                std.debug.print("thumbnails: not available: {any}\n", .{err});
                break :blk null;
            };
            if (thumbs) |t| {
                photos.?.thumb_hints = t.hints();
                // Other devices are asked through the folder's block
                // manager, and ask this one through the discovery node
                // (GET_DERIVED): its handlers are drained before `t` is
                // freed.
                t.remote = t.clusterRemote();
                discovery_node.derived_source = t.source();
            }
        }
        errdefer if (thumbs) |t| {
            discovery_node.derived_source = null;
            t.destroy();
        };
        // Adds to the folder: freed before it.
        const uploads: ?*fs.uploads.Uploads = if (swarm) |folder|
            try fs.uploads.Uploads.create(allocator, std.Io.Threaded.global_single_threaded.io(), folder, cfg.storage.storage_path)
        else
            null;
        errdefer if (uploads) |u| u.destroy();

        const ring = try allocator.create(HashRing);
        ring.* = HashRing.init(allocator);
        errdefer {
            ring.deinit();
            allocator.destroy(ring);
        }

        // If storage is enabled, add ourselves to the ring
        if (cfg.storage.enabled) {
            try ring.addNode(connection_manager.node_id, 10);
        }

        var device_paths = try device.paths.Paths.resolve(allocator, cfg.node.key_path);
        errdefer device_paths.deinit(allocator);
        const device_identity = try device.identity.Identity.loadOrCreate(device_paths.identity);
        // Heap allocated so the authenticator's pointer stays valid after the
        // Node value is copied out of init().
        const trust_store = try allocator.create(device.trust.Store);
        errdefer allocator.destroy(trust_store);
        trust_store.* = try device.trust.Store.load(allocator, device_paths.trust, device_identity.seed());
        errdefer trust_store.deinit();
        const known_peers = try allocator.create(net.discovery.known_peers.KnownPeers);
        errdefer allocator.destroy(known_peers);
        known_peers.* = try net.discovery.known_peers.KnownPeers.load(allocator, std.Io.Threaded.global_single_threaded.io(), device_paths.peers);
        errdefer known_peers.deinit();

        // Revocations are signed with the device identity and recorded in
        // the same trust store the handshake policy reads.
        discovery_node.trust_store = trust_store;
        // A revoked device stops being a holder too (cluster/holders.zig).
        // Every revocation, from a peer, this device or another process on
        // this config (the disk merge), has the same effect: membershipRevoked.
        discovery_node.revocation_sink = .{ .ctx = block_manager, .revokedFn = membershipRevoked };
        trust_store.revoked_hook = .{ .ctx = block_manager, .revokedFn = trustMembershipRevoked };

        // Folder backups a backup device kept on its own before they went
        // into the swarm folder move there, once (fs/backup_import.zig).
        if (store) |s| if (swarm) |folder| {
            const state_path = try std.fmt.allocPrint(allocator, "{s}.backups", .{cfg.storage.storage_path});
            defer allocator.free(state_path);
            _ = fs.backup_import.migrateOldBackups(allocator, std.Io.Threaded.global_single_threaded.io(), folder, s, trust_store, state_path) catch |err|
                std.debug.print("backup: moving the old folder backups failed (kept for next start): {any}\n", .{err});
        };
        discovery_node.device_identity = device_identity;

        const policy_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(device_paths.trust) orelse ".", "swarm.policy" });
        defer allocator.free(policy_path);
        const policy = try device.policy.Policy.load(allocator, policy_path);
        errdefer policy.destroy();

        // The keeper copies what the swarm folder says this device keeps;
        // its thread starts with the listener.
        var keeper: ?*cluster.keeper.Keeper = null;
        if (store) |s| if (block_manager.fetcher != null) {
            const k = try allocator.create(cluster.keeper.Keeper);
            k.* = cluster.keeper.Keeper.init(allocator, &block_manager.fetcher.?, s);
            keeper = k;
            if (swarm) |folder| {
                folder.placement = .{ .trust = trust_store, .policy = policy, .self_device = net.id.DeviceID.fromPublicKey(device_identity.publicKey()) };
                folder.keeper = k;
                try k.register(folder.keeperProvider());
            }
        };
        errdefer if (keeper) |k| allocator.destroy(k);
        // Runs first on failure (errdefers unwind in reverse): the threads
        // started above stop before the keeper and the rest are freed.
        errdefer {
            if (swarm) |f| f.stop();
            if (shares) |index| index.stop();
        }
        discovery_node.policy = policy;

        const membership_nickname = try allocator.dupe(u8, cfg.node.nickname);
        errdefer allocator.free(membership_nickname);
        const membership = try allocator.create(device.membership.Membership);
        errdefer allocator.destroy(membership);
        membership.* = .{
            .allocator = allocator,
            .identity = device_identity,
            .transport_key = connection_manager.identity_key.public_key,
            .nickname = membership_nickname,
            .node_port = cfg.network.port,
            .swarm_key = device.membership.Membership.swarmKey(cfg.node.swarm_key),
            .trust = trust_store,
            .hooks = .{ .ctx = block_manager, .trustedFn = membershipTrusted, .revokedFn = membershipRevoked },
        };
        if (keeper) |k| discovery_node.on_policy_change = .{ .ctx = k, .func = wakeKeeper };

        // This device's say in the swarm's policy: whether it accepts copies
        // (signed again only when it changed), and --copies.
        _ = policy.setAccepts(device_identity, trust_store, cfg.storage.accept_copies, nowSeconds()) catch |err| std.debug.print("policy: accept_copies not signed: {any}\n", .{err});
        if (cfg.storage.set_copies) |n| _ = policy.setCopies(device_identity, trust_store, n, nowSeconds()) catch |err| std.debug.print("policy: copies not set: {any}\n", .{err});

        const info_provider = try allocator.create(InfoProvider);
        errdefer allocator.destroy(info_provider);
        info_provider.* = .{
            .store = store,
            .storage_path = cfg.storage.storage_path,
            .shares = shares,
            .swarm = swarm,
            .trust = trust_store,
            .manager = connection_manager,
            .block_manager = block_manager,
            .started_at = node_info.nowSeconds(),
            .deep_backup = .init(cfg.storage.deep_backup),
        };
        info_provider.storage_path = try allocator.dupe(u8, cfg.storage.storage_path);
        errdefer allocator.free(info_provider.storage_path);
        discovery_node.info_source = .{ .ctx = info_provider, .infoFn = InfoProvider.infoErased };

        connection_manager.setDeviceAuthenticator(.{
            .identity = device_identity,
            .trust = trust_store,
            .require_trusted = cfg.security.require_trusted_devices,
        });

        const bootstrap_running = try allocator.create(std.atomic.Value(bool));
        errdefer allocator.destroy(bootstrap_running);
        bootstrap_running.* = std.atomic.Value(bool).init(true);

        // Start only after all fallible allocations: error cleanup cannot
        // leave manager threads accessing resources already destroyed.
        try connection_manager.start();

        // Devices none of whose addresses answer are reached through
        // another device (net/transport/relay.zig). Last: nothing fails
        // after this, so the manager never outlives the node it points to.
        discovery_node.enableRelay();

        // The local swarm API, published next to the device files. Optional:
        // a node that can't serve it still runs.
        var api: ?*swarm_api.Server = null;
        if (swarm) |folder| {
            const dir = std.fs.path.dirname(device_paths.identity) orelse ".";
            api = swarm_api.Server.start(allocator, folder, photos, thumbs, dir) catch |err| blk: {
                std.debug.print("swarm api: not started: {any}\n", .{err});
                break :blk null;
            };
        }
        // Frames of films, for their thumbnails: ffmpeg reads a film from
        // the local API, so only with both does this device take them, and
        // say so to the others (they ask it first for a film's). Looking
        // for ffmpeg runs it once: a moment, here at the start.
        if (thumbs) |t| if (api) |server| {
            codec.video.configure(cfg.storage.ffmpeg_path);
            t.setVideoInput(server.videoInput());
            discovery_node.setRole(net.discovery.rpc.Roles.video_thumbs, t.canTakeFrames());
        };

        return Node{
            .swarm_backup = .init(cfg.storage.swarm_backup),
            .swarm_api = api,
            .allocator = allocator,
            .connection_manager = connection_manager,
            .store = store,
            .discovery_node = discovery_node,
            .block_manager = block_manager,
            .ring = ring,
            .device_paths = device_paths,
            .device_identity = device_identity,
            .trust_store = trust_store,
            .known_peers = known_peers,
            .info_provider = info_provider,
            .shares = shares,
            .swarm = swarm,
            .notes = notes,
            .photos = photos,
            .thumbs = thumbs,
            .uploads = uploads,
            .read_ahead = read_ahead,
            .policy = policy,
            .membership = membership,
            .membership_nickname = membership_nickname,
            .keeper = keeper,
            .bootstrap_running = bootstrap_running,
            .bootstrap_thread = null,
            .lock = lock,
            .backup_import = backup_import,
        };
    }

    pub fn deinit(self: *Node) void {
        self.stopWebDavService();
        // The local API's backup requests work on the uploader: none is
        // left when this returns.
        if (self.swarm_api) |api| {
            api.setReload(null);
            api.setBackup(null);
        }
        self.offsite_mutex.lock();
        self.offsite_hosted = false;
        if (self.offsite) |worker| worker.destroy();
        self.offsite = null;
        if (self.swarm_api) |api| api.setBackup(null);
        self.offsite_mutex.unlock();
        if (self.config_path) |path| self.allocator.free(path);
        self.config_path = null;
        self.stopCacheThread();
        self.bootstrap_running.store(false, .release);
        if (self.bootstrap_thread) |t| {
            t.join();
        }
        self.allocator.destroy(self.bootstrap_running);

        // Stop network traffic, then wait for request handlers still running
        // on detached threads. Everything freed below is reachable from them,
        // so nothing is freed before this returns.
        // First: its requests read and write the swarm folder.
        // The thumbnails stop reading films through it before it goes:
        // requests of other devices may still be answered (drained below).
        if (self.thumbs) |t| t.setVideoInput(null);
        if (self.swarm_api) |api| api.stop();
        self.swarm_api = null;
        self.connection_manager.stop();
        self.discovery_node.drainHandlers();
        self.connection_manager.relay_dialer = null;
        // Every background thread stops before anything they use is freed:
        // a sync round wakes the keeper, read-ahead workers read shared
        // files through the store, backups read the swarm folder.
        if (self.swarm) |folder| folder.stop();
        if (self.shares) |index| index.stop();
        if (self.keeper) |k| k.stop();
        if (self.read_ahead) |ra| ra.destroy(); // joins its workers
        // Then freed, users before what they use.
        if (self.photos) |p| p.destroy(); // its readers (the API, the handlers) are gone
        if (self.uploads) |u| u.destroy(); // its pieces go with it; before the folder it adds to
        // After the timeline that asks it and the handlers that answer
        // other devices from it (drained above), before the folder and the
        // store it reads.
        if (self.thumbs) |t| t.destroy();
        if (self.swarm) |folder| folder.destroy();
        if (self.notes) |n| { // its hooks ran on the folder's thread, now gone
            n.deinit();
            self.allocator.destroy(n);
        }
        if (self.backup_import) |b| b.destroy(); // its thread (the swarm's) is stopped
        if (self.shares) |index| index.destroy();
        if (self.keeper) |k| self.allocator.destroy(k);

        self.known_peers.deinit();
        self.allocator.destroy(self.known_peers);
        self.redial.deinit(self.allocator);
        self.membership.close();
        self.allocator.destroy(self.membership);
        self.allocator.free(self.membership_nickname);
        self.policy.destroy();
        self.trust_store.deinit();
        self.allocator.free(self.info_provider.storage_path);
        self.allocator.destroy(self.info_provider);
        self.allocator.destroy(self.trust_store);
        self.device_paths.deinit(self.allocator);

        self.ring.deinit();
        self.allocator.destroy(self.ring);
        self.block_manager.deinit();
        self.discovery_node.deinit();
        self.allocator.destroy(self.discovery_node);
        if (self.store) |s| {
            s.deinit();
            self.allocator.destroy(s);
        }
        self.connection_manager.deinit();
        self.allocator.destroy(self.connection_manager);
        // Last: another node may start once everything is saved and closed.
        self.lock.close(std.Io.Threaded.global_single_threaded.io());
    }

    pub const Delivery = struct {
        /// Trust-store label, or a short device ID for unpaired devices.
        name: []u8,
        status: enum { delivered, refused, not_paired, offline, failed },
    };

    /// Hands a new swarm key to every reachable *trusted* device. Peers
    /// whose verified device identity isn't in the trust store are skipped
    /// (they only know the old key); trusted devices that can't be reached
    /// are reported offline. Names are owned by the caller (free each and
    /// the slice).
    pub fn rotateSwarmKey(self: *Node, allocator: std.mem.Allocator, new_key: [32]u8, epoch: u64) ![]Delivery {
        var out: std.ArrayList(Delivery) = .empty;
        errdefer {
            for (out.items) |d| allocator.free(d.name);
            out.deinit(allocator);
        }
        var reached: std.ArrayList(net.id.DeviceID) = .empty;
        defer reached.deinit(allocator);

        const peers = try fs.remote.knownPeers(self.block_manager, allocator);
        defer allocator.free(peers);
        for (peers) |peer| {
            const conn = self.block_manager.connectTo(peer) catch continue;
            defer conn.deinit();
            const legacy_device = conn.getRemoteDeviceID() orelse continue;
            const dev = net.id.DeviceID{ .bytes = legacy_device.bytes };
            const entry = self.trust_store.lookup(dev);
            const trusted = entry != null and self.trust_store.isTrusted(dev);
            if (!trusted) {
                const hex = std.fmt.bytesToHex(dev.bytes[0..4].*, .lower);
                try out.append(allocator, .{ .name = try allocator.dupe(u8, &hex), .status = .not_paired });
                continue;
            }
            try reached.append(allocator, dev);
            const ok = self.discovery_node.sendRotation(conn, new_key, epoch) catch |err| blk: {
                std.debug.print("rotation: sending to {s} failed: {any}\n", .{ entry.?.labelSlice(), err });
                break :blk null;
            };
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, entry.?.labelSlice()),
                .status = if (ok) |accepted| (if (accepted) .delivered else .refused) else .failed,
            });
        }
        // Paired devices that weren't reachable keep the old key.
        const entries = try self.trust_store.copyEntries(allocator);
        defer allocator.free(entries);
        for (entries) |e| {
            const dev = net.id.DeviceID.fromPublicKey(e.public_key);
            if (!self.trust_store.isTrusted(dev)) continue;
            const seen = for (reached.items) |r| {
                if (r.eql(dev)) break true;
            } else false;
            if (seen) continue;
            try out.append(allocator, .{ .name = try allocator.dupe(u8, e.labelSlice()), .status = .offline });
        }
        self.discovery_node.setSwarmEpoch(epoch);
        return out.toOwnedSlice(allocator);
    }

    /// Starts the listener, then blocks until `running` is cleared.
    pub fn run(self: *Node, running: *std.atomic.Value(bool), cfg: config.Config) !void {
        try self.listen(running, cfg);
        while (running.load(.acquire)) {
            sync.sleep(100 * std.time.ns_per_ms);
        }
        // Signal bootstrap thread to stop if main loop stops
        self.bootstrap_running.store(false, .release);
    }

    // ---- Reading files ----

    /// A file to read: a swarm folder file (its CID and the device that
    /// wrote that version), or a file a device shares.
    pub const FileSource = union(enum) {
        swarm: struct { cid: [32]u8, author: [32]u8 },
        share: struct { peer: net.id.NodeID, cid: [32]u8 },
    };

    /// Reads up to `dest.len` bytes at `offset`; 0 at the end. Blocks come
    /// from wherever they are held (cluster/fetcher.zig).
    pub fn readFile(self: *Node, allocator: std.mem.Allocator, source: FileSource, offset: u64, dest: []u8) !usize {
        if (self.store == null) return error.StorageDisabled;
        return switch (source) {
            .swarm => |f| (self.swarm orelse return error.StorageDisabled).readAt(allocator, f.cid, f.author, offset, dest),
            .share => |f| fs.remote.readShareAt(allocator, self.block_manager, self.read_ahead, f.peer, f.cid, offset, dest),
        };
    }

    // ---- Photos ----

    /// The photos timeline `filter` leaves: how many pictures and films,
    /// their times and folders (fs/photos.zig). Allocated in `arena`.
    pub fn photosIndex(self: *Node, arena: std.mem.Allocator, filter: fs.photos.Filter) !fs.photos.Index {
        return (self.photos orelse return error.StorageDisabled).index(arena, filter);
    }

    /// `count` items of that timeline from `start` (500 at most), as of
    /// the index's `generation`: error.Stale once the folder changed
    /// (0: as it is now). Allocated in `arena`.
    pub fn photosPage(self: *Node, arena: std.mem.Allocator, generation: u64, filter: fs.photos.Filter, start: u32, count: u32) !fs.photos.Page {
        return (self.photos orelse return error.StorageDisabled).page(arena, generation, filter, start, count);
    }

    /// The thumbnail of the swarm folder file `cid` (a small JPEG), which
    /// `author` wrote and whose name says it is a `kind` (`.other` when
    /// the caller has no name): its length, to read with `thumbRead`; or
    /// that none can be made, that one is being made, or that it can't be
    /// had now (fs/thumbs.zig). Waits `deadline_ms` at most. A file's
    /// blocks are never fetched for it.
    pub fn thumbnail(self: *Node, allocator: std.mem.Allocator, cid: [32]u8, author: [32]u8, kind: fs.media.Kind, deadline_ms: u32) !fs.thumbs.Result {
        return (self.thumbs orelse return error.StorageDisabled).get(allocator, cid, author, kind, deadline_ms);
    }

    /// Copies that thumbnail's bytes from `offset` into `dest`; how many
    /// (less than `dest.len` only at its end). error.FileNotFound when
    /// `thumbnail` didn't answer a length for it.
    pub fn thumbRead(self: *Node, cid: [32]u8, offset: u64, dest: []u8) !usize {
        return (self.thumbs orelse return error.StorageDisabled).read(cid, offset, dest);
    }

    /// The whole thumbnail `thumbnail` said has `len` bytes. Caller-owned.
    pub fn thumbBytes(self: *Node, allocator: std.mem.Allocator, cid: [32]u8, len: u32) ![]u8 {
        return (self.thumbs orelse return error.StorageDisabled).readAll(allocator, cid, len);
    }

    /// The embedded preview JPEG of a RAW photo in the swarm folder (`cid`,
    /// `author`). Caller-owned. Bounded to files <= 256 MiB.
    pub fn rawPreview(self: *Node, allocator: std.mem.Allocator, cid: [32]u8, author: [32]u8) ![]u8 {
        const swarm = self.swarm orelse return error.StorageDisabled;
        return fs.raw_preview.preview(allocator, swarm, cid, author);
    }

    /// A file's DAG and chunks (File Details), its blocks fetched from the
    /// same holders a read would use. Loads only parent blocks.
    /// Prepares a new Mount configured with this node's swarm folder and read-ahead.
    pub fn newMount(self: *Node, allocator: std.mem.Allocator) !if (can_mount) fs.fuse.Mount else void {
        if (!can_mount) return error.Unsupported;
        const store = self.store orelse return error.StorageDisabled;
        var mount = try fs.fuse.Mount.init(allocator, self.block_manager, store);
        mount.swarm = self.swarm;
        mount.read_ahead = self.read_ahead;
        return mount;
    }

    /// The mount where there is no FUSE: a WebDAV server on 127.0.0.1:`port`
    /// (0: any free port) with this node's devices and swarm folder,
    /// mounted at `target` when given (a folder on macOS, a drive letter on
    /// Windows). Stop it with `Mount.stop`, before the node goes.
    pub fn startWebDav(self: *Node, allocator: std.mem.Allocator, port: u16, target: ?[]const u8) !*webdav_mount.Mount {
        return self.startWebDavLogin(allocator, port, target, .{});
    }

    pub fn startWebDavLogin(self: *Node, allocator: std.mem.Allocator, port: u16, target: ?[]const u8, login: config.Config.WebDavConfig) !*webdav_mount.Mount {
        if (self.store == null) return error.StorageDisabled;
        const server = try allocator.create(webdav.Server);
        server.* = webdav.Server.init(allocator, self.block_manager);
        server.swarm = self.swarm;
        server.read_ahead = self.read_ahead;
        server.setLogin(login) catch |err| {
            server.deinit();
            allocator.destroy(server);
            return err;
        };
        server.start(port) catch |err| {
            server.deinit();
            allocator.destroy(server);
            return err;
        };
        return webdav_mount.start(allocator, server, target);
    }

    pub fn stopWebDavService(self: *Node) void {
        if (self.webdav_service) |service| service.stop();
        self.webdav_service = null;
    }

    /// Caller serializes changes with the host's node lock.
    pub fn configureWebDav(self: *Node, cfg: config.Config.WebDavConfig) !void {
        try @import("webdav/login.zig").validate(cfg);
        self.stopWebDavService();
        if (cfg.port == 0) return;
        self.webdav_service = try self.startWebDavLogin(self.allocator, cfg.port, null, cfg);
    }

    pub fn inspectFile(self: *Node, allocator: std.mem.Allocator, source: FileSource) !fs.inspect.Inspection {
        if (self.store == null) return error.StorageDisabled;
        var buffer = fs.remote.holdersBuffer();
        const root, const holders = switch (source) {
            .swarm => |f| .{ f.cid, (self.swarm orelse return error.StorageDisabled).holdersOf(allocator, &f.cid, .{ .bytes = f.author }, &buffer) },
            .share => |f| .{ f.cid, fs.remote.holderListFor(self.block_manager, f.peer, &buffer) },
        };
        var from = fs.remote.Source{ .block_manager = self.block_manager, .root = root, .holders = holders };
        return fs.inspect.inspect(allocator, from.loader(), root);
    }

    /// Follows a saveFile copy: `on_bytes` after every chunk with the bytes
    /// written so far; `cancel` set stops it with error.Canceled.
    pub const SaveProgress = struct {
        ctx: ?*anyopaque = null,
        on_bytes: ?*const fn (ctx: ?*anyopaque, done: u64) void = null,
        cancel: ?*const std.atomic.Value(bool) = null,
    };

    /// Copies a file to `path`, which must not exist (deleted again if the
    /// copy fails). The file must match the size from its listing.
    pub fn saveFile(self: *Node, allocator: std.mem.Allocator, source: FileSource, path: []const u8, size: u64, progress: SaveProgress) !u64 {
        try fs.folder_download.checkCanceled(progress.cancel);
        const chunk = try allocator.alloc(u8, save_chunk_size);
        defer allocator.free(chunk);
        return self.saveFileAt(allocator, chunk, source, .cwd(), path, size, progress);
    }

    const save_chunk_size = 1024 * 1024;

    fn saveFileAt(self: *Node, allocator: std.mem.Allocator, chunk: []u8, source: FileSource, dir: std.Io.Dir, path: []const u8, size: u64, progress: SaveProgress) !u64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        try fs.folder_download.checkCanceled(progress.cancel);
        var file = try dir.createFile(io, path, .{ .exclusive = true });
        errdefer dir.deleteFile(io, path) catch {};
        defer file.close(io);
        var offset: u64 = 0;
        // Bounded by the file's size: every round reads more of it, or ends.
        while (true) {
            const n = try self.readFile(allocator, source, offset, chunk);
            try fs.folder_download.checkCanceled(progress.cancel);
            if (n == 0) break;
            if (n > size - offset) return error.FileTooLarge;
            try file.writePositionalAll(io, chunk[0..n], offset);
            offset += n;
            if (progress.on_bytes) |f| f(progress.ctx, offset);
            if (progress.cancel) |c| if (c.load(.acquire)) return error.Canceled;
        }
        if (offset != size) return error.FileIncomplete;
        return offset;
    }

    pub const FolderSource = union(enum) {
        swarm: []const u8,
        share: struct { peer: net.id.NodeID, cid: [32]u8 },
    };

    pub const PlannedFile = struct { rel_path: []const u8, source: FileSource, size: u64 };
    pub const FolderPlan = struct {
        files: []const PlannedFile,
        total_bytes: u64,
        dirs: []const []const u8 = &.{},
        skipped: []const []const u8 = &.{},
    };

    /// Lists the subtree in `arena` without fetching its file contents.
    pub fn planFolder(self: *Node, arena: std.mem.Allocator, source: FolderSource) !FolderPlan {
        return self.planFolderCancelable(arena, source, null);
    }

    pub fn planFolderCancelable(self: *Node, arena: std.mem.Allocator, source: FolderSource, cancel: fs.folder_download.Cancel) !FolderPlan {
        const walk = fs.folder_download;
        try walk.checkCanceled(cancel);
        const found = switch (source) {
            .swarm => |dir| blk: {
                const swarm = self.swarm orelse return error.StorageDisabled;
                if (swarm.awaitingFirstSync()) return error.NotSynced;
                break :blk try walk.walkSwarmCancelable(arena, swarm, dir, cancel);
            },
            .share => |share| blk: {
                if (self.store == null) return error.StorageDisabled;
                var remote: fs.Remote = .{ .block_manager = self.block_manager, .peer = share.peer };
                break :blk try walk.walkShareCancelable(arena, remote.loader(), share.cid, cancel);
            },
        };
        const files = try arena.alloc(PlannedFile, found.files.len);
        var total_bytes: u64 = 0;
        for (found.files, files) |f, *out| {
            try walk.checkCanceled(cancel);
            total_bytes = std.math.add(u64, total_bytes, f.size) catch return error.FolderTooLarge;
            out.* = .{
                .rel_path = f.rel_path,
                .size = f.size,
                .source = switch (source) {
                    .swarm => .{ .swarm = .{ .cid = f.cid, .author = f.author.? } },
                    .share => |share| .{ .share = .{ .cid = f.cid, .peer = share.peer } },
                },
            };
        }
        return .{ .files = files, .dirs = found.dirs, .skipped = found.skipped, .total_bytes = total_bytes };
    }

    pub const FolderProgress = struct {
        ctx: ?*anyopaque = null,
        /// Called once after opening the new root, before copying any entries.
        on_created: ?*const fn (ctx: ?*anyopaque, identity: u64) void = null,
        /// Called if deleting the output after a fatal error fails.
        on_cleanup_failed: ?*const fn (ctx: ?*anyopaque) void = null,
        /// Includes attempted files. Bytes of a failed file are rolled back.
        on_progress: ?*const fn (ctx: ?*anyopaque, files_done: u32, bytes_done: u64) void = null,
        cancel: fs.folder_download.Cancel = null,
    };

    pub const FolderResult = struct {
        files_saved: u32 = 0,
        files_attempted: u32 = 0,
        bytes: u64 = 0,
        /// Failed entries, including directories and skipped names.
        failed: u32 = 0,
        failed_paths: [][]const u8 = &.{},
        first_error: ?anyerror = null,

        fn reportFailure(self: *FolderResult, allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), path: []const u8, err: anyerror) !void {
            switch (err) {
                error.Canceled, error.NoSpaceLeft, error.DiskQuota, error.AccessDenied, error.PermissionDenied, error.OutOfMemory => return err,
                else => {},
            }
            self.failed += 1;
            if (self.first_error == null) self.first_error = err;
            if (paths.items.len < 20) {
                try paths.ensureUnusedCapacity(allocator, 1);
                paths.appendAssumeCapacity(try allocator.dupe(u8, path));
            }
        }

        pub fn deinit(self: FolderResult, allocator: std.mem.Allocator) void {
            for (self.failed_paths) |path| allocator.free(path);
            allocator.free(self.failed_paths);
        }
    };

    const FolderCopy = struct {
        progress: FolderProgress,
        attempted: u32 = 0,
        bytes: u64 = 0,

        fn onBytes(ctx: ?*anyopaque, done: u64) void {
            const copy: *FolderCopy = @ptrCast(@alignCast(ctx.?));
            copy.emit(copy.bytes +| done);
        }

        fn emit(self: *const FolderCopy, bytes: u64) void {
            if (self.progress.on_progress) |f| f(self.progress.ctx, self.attempted, bytes);
        }
    };

    /// Copies into a new directory. File failures are reported in the result;
    /// a fatal error attempts to remove the output directory.
    pub fn saveFolder(self: *Node, allocator: std.mem.Allocator, plan: FolderPlan, dest_dir: []const u8, progress: FolderProgress) !FolderResult {
        const walk = fs.folder_download;
        try walk.checkCanceled(progress.cancel);
        if (plan.files.len > walk.max_files or plan.dirs.len > walk.max_dirs or
            plan.skipped.len > walk.max_files + walk.max_dirs - plan.files.len - plan.dirs.len) return error.FolderTooLarge;
        for (plan.dirs) |path| try walk.validatePath(path, true);
        for (plan.files) |f| try walk.validatePath(f.rel_path, false);

        const io = std.Io.Threaded.global_single_threaded.io();
        const leaf = std.fs.path.basename(dest_dir);
        if (!walk.validName(leaf)) return error.InvalidName;
        const parent = if (std.fs.path.dirname(dest_dir)) |path| try std.Io.Dir.cwd().openDir(io, path, .{}) else std.Io.Dir.cwd();
        defer if (std.fs.path.dirname(dest_dir) != null) parent.close(io);
        try parent.createDir(io, leaf, .default_dir);
        // Set once the root is open; the rollback deletes only that folder.
        var root_inode: ?std.Io.File.INode = null;
        errdefer rollbackFolder(io, parent, leaf, root_inode, progress);
        const root = try parent.openDir(io, leaf, .{ .follow_symlinks = false });
        defer root.close(io);
        root_inode = (try root.stat(io)).inode;
        if (progress.on_created) |created| created(progress.ctx, inodeId(root_inode.?));

        var result: FolderResult = .{};
        var failed: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (failed.items) |path| allocator.free(path);
            failed.deinit(allocator);
        }
        for (plan.skipped) |path| {
            try walk.checkCanceled(progress.cancel);
            try result.reportFailure(allocator, &failed, path, error.UnsupportedName);
        }
        const chunk: []u8 = if (plan.files.len == 0) &.{} else try allocator.alloc(u8, save_chunk_size);
        defer allocator.free(chunk);
        var copy: FolderCopy = .{ .progress = progress };
        for (plan.files) |f| {
            try walk.checkCanceled(progress.cancel);
            const saved = self.savePlannedFile(allocator, chunk, io, root, f, .{
                .ctx = &copy,
                .on_bytes = FolderCopy.onBytes,
                .cancel = progress.cancel,
            });
            if (saved) |n| {
                result.files_saved += 1;
                result.bytes = std.math.add(u64, result.bytes, n) catch return error.FolderTooLarge;
            } else |err| {
                try result.reportFailure(allocator, &failed, f.rel_path, err);
            }
            copy.attempted += 1;
            copy.bytes = result.bytes;
            copy.emit(result.bytes);
        }

        for (plan.dirs) |path| {
            try walk.checkCanceled(progress.cancel);
            const dir = openFolderPath(io, root, path) catch |err| {
                try result.reportFailure(allocator, &failed, path, err);
                continue;
            };
            dir.close(io);
        }
        try walk.checkCanceled(progress.cancel);
        result.files_attempted = copy.attempted;
        result.failed_paths = try failed.toOwnedSlice(allocator);
        return result;
    }

    fn savePlannedFile(self: *Node, allocator: std.mem.Allocator, chunk: []u8, io: std.Io, root: std.Io.Dir, file: PlannedFile, progress: SaveProgress) !u64 {
        const slash = std.mem.lastIndexOfScalar(u8, file.rel_path, '/');
        const dir = if (slash) |split| try openFolderPath(io, root, file.rel_path[0..split]) else root;
        defer if (slash != null) dir.close(io);
        const name = if (slash) |split| file.rel_path[split + 1 ..] else file.rel_path;
        return self.saveFileAt(allocator, chunk, file.source, dir, name, file.size, progress);
    }

    /// A file's inode as a u64 on every OS: Windows reports a signed file index.
    pub fn inodeId(inode: std.Io.File.INode) u64 {
        const Bits = std.meta.Int(.unsigned, @bitSizeOf(std.Io.File.INode));
        const bits: Bits = @bitCast(inode);
        return if (@bitSizeOf(Bits) > 64) @truncate(bits) else bits;
    }

    /// Deletes a failed saveFolder's output, but only the folder it created:
    /// if the name now holds something else (moved and replaced while the
    /// copy ran), both are left and the caller hears the cleanup failed.
    /// Before the root was opened only an empty folder is removed.
    fn rollbackFolder(io: std.Io, parent: std.Io.Dir, leaf: []const u8, root_inode: ?std.Io.File.INode, progress: FolderProgress) void {
        const ok = blk: {
            const inode = root_inode orelse break :blk if (parent.deleteDir(io, leaf)) true else |_| false;
            const st = parent.statFile(io, leaf, .{ .follow_symlinks = false }) catch break :blk false;
            if (st.kind != .directory or st.inode != inode) break :blk false;
            parent.deleteTree(io, leaf) catch break :blk false;
            break :blk true;
        };
        if (!ok) if (progress.on_cleanup_failed) |failed| failed(progress.ctx);
    }

    /// The path's names were checked before writing. Open one component at
    /// a time without following links, and never resolve a peer path from cwd.
    fn openFolderPath(io: std.Io, root: std.Io.Dir, path: []const u8) !std.Io.Dir {
        var parts = std.mem.splitScalar(u8, path, '/');
        var current = root;
        var owned = false;
        errdefer if (owned) current.close(io);
        while (parts.next()) |name| {
            current.createDir(io, name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            const next = try current.openDir(io, name, .{ .follow_symlinks = false });
            if (owned) current.close(io);
            current = next;
            owned = true;
        }
        return current;
    }

    // ---- Settings applied to the running node (settings.zig saves them) ----

    /// Keep a copy of every swarm folder file here, or not; peers learn it
    /// from the roles in pings. Turning it off turns deep backup off: there
    /// is no whole backup left to send.
    pub fn setSwarmBackup(self: *Node, on: bool) !void {
        if (self.swarm) |folder| try folder.setBackup(on);
        self.swarm_backup.store(on, .release);
        if (!on) self.info_provider.deep_backup.store(false, .release);
        self.announceBackupRoles();
    }

    /// Send the whole swarm backup to the cold offsite targets, or stop.
    /// Turning it on turns swarm backup on: the device must hold every
    /// block to upload it. Applied at once (cluster/offsite_worker.zig).
    pub fn setDeepBackup(self: *Node, on: bool) !void {
        if (on and !self.swarm_backup.load(.acquire)) try self.setSwarmBackup(true);
        self.info_provider.deep_backup.store(on, .release);
        self.announceBackupRoles();
    }

    fn backupRoles(self: *Node) offsite_worker.Roles {
        return .{ .swarm_backup = self.swarm_backup.load(.acquire), .deep_backup = self.info_provider.deep_backup.load(.acquire) };
    }

    /// Tells the peers (pings) and the offsite worker the backup roles.
    fn announceBackupRoles(self: *Node) void {
        const roles = self.backupRoles();
        self.discovery_node.setRole(net.discovery.rpc.Roles.swarm_backup, roles.swarm_backup);
        self.discovery_node.setRole(net.discovery.rpc.Roles.deep_backup, roles.deep_backup);
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        if (self.offsite) |worker| worker.setRoles(roles);
    }

    /// Whether this device keeps copies of other devices' swarm files:
    /// signed into the swarm's policy (spread on the next pings) and
    /// announced in the roles.
    pub fn setAcceptCopies(self: *Node, on: bool) !void {
        _ = try self.policy.setAccepts(self.device_identity, self.trust_store, on, nowSeconds());
        self.discovery_node.setRole(net.discovery.rpc.Roles.accepts_copies, on);
        if (self.keeper) |k| k.wake();
    }

    /// The swarm's `copies`, signed by this device; the keeper re-plans.
    pub fn setCopies(self: *Node, n: u8) !void {
        _ = try self.policy.setCopies(self.device_identity, self.trust_store, n, nowSeconds());
        if (self.keeper) |k| k.wake();
    }

    /// Shares a folder (scanned at once), or replaces the folder of a share.
    pub fn addShare(self: *Node, name: []const u8, path: []const u8) !void {
        const index = self.shares orelse return error.StorageDisabled;
        try index.add(name, path);
        try index.start();
    }

    /// Stops sharing a folder; false if it wasn't shared.
    pub fn removeShare(self: *Node, name: []const u8) !bool {
        const index = self.shares orelse return error.StorageDisabled;
        return index.remove(name);
    }

    /// Asks the swarm's backup devices to keep a copy of a share, or stops
    /// asking (copies already made stay on them).
    pub fn setShareBackup(self: *Node, name: []const u8, on: bool) !void {
        const index = self.shares orelse return error.StorageDisabled;
        try index.setBackup(name, on);
    }

    pub const BackupStatus = struct {
        /// The shares marked for backup, where they are in the swarm folder.
        shares: []fs.backup_import.BackupImport.ShareStatus,
        /// The swarm backup devices met (each keeps every swarm file).
        keepers: [][]const u8,
    };

    /// Where this device's marked shares are kept: in the swarm folder,
    /// copied by every swarm backup device. Allocated in `allocator`: pass
    /// an arena.
    pub fn backupStatus(self: *Node, allocator: std.mem.Allocator) !BackupStatus {
        const imp = self.backup_import orelse return error.StorageDisabled;
        var keepers: std.ArrayList([]const u8) = .empty;
        const entries = try self.trust_store.copyEntries(allocator);
        for (entries) |e| {
            const transport = net.id.NodeID.fromPublicKey(e.transport_key);
            const roles = self.discovery_node.peerRoles(transport) orelse continue;
            if (roles & net.discovery.rpc.Roles.swarm_backup != 0) try keepers.append(allocator, try allocator.dupe(u8, e.labelSlice()));
        }
        return .{ .shares = try imp.status(allocator), .keepers = try keepers.toOwnedSlice(allocator) };
    }

    /// The read cache's size and limit.
    pub fn cacheStats(self: *Node) !storage.engine.StorageEngine.CacheStats {
        const store = self.store orelse return error.StorageDisabled;
        return store.cacheStats();
    }

    /// Empties the read cache; returns the bytes freed. Kept blocks stay.
    pub fn clearCache(self: *Node) !u64 {
        const store = self.store orelse return error.StorageDisabled;
        return store.clearCache();
    }

    /// The read cache's limit in MiB (0: none).
    pub fn setCacheLimit(self: *Node, mb: u64) !void {
        const store = self.store orelse return error.StorageDisabled;
        const bytes = std.math.mul(u64, mb, 1024 * 1024) catch return error.InvalidLimit;
        try store.setCacheLimit(if (mb == 0) null else bytes);
    }

    /// Shared offsite status for settings/mobile; null when not configured on
    /// this keeper. Detailed bucket/snapshot queries use backup_service.
    pub fn offsiteStatus(self: *Node) ?offsite_worker.Status {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        return if (self.offsite) |worker| worker.status() else null;
    }

    pub fn deepBackup(self: *Node) bool {
        return self.info_provider.deep_backup.load(.acquire);
    }

    /// The archive (cold) target's state; null when none is configured: a
    /// deep backup device then has nowhere to send its backup.
    pub fn archiveStatus(self: *Node) ?offsite_worker.Status {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        return if (self.offsite) |worker| worker.archiveStatus() else null;
    }

    /// Every offsite target and how its uploads go, as the local API's
    /// `backup` lists them (backup/service.zig `overview`); the caller
    /// frees it with `backup_service.deinitOverview`.
    pub fn backupOverview(self: *Node, allocator: std.mem.Allocator) !backup_service.Overview {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        return backup_service.overview(allocator, self.offsite orelse return error.BackupNotConfigured);
    }

    pub fn runOffsite(self: *Node) !void {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        const worker = self.offsite orelse return error.BackupNotConfigured;
        try worker.round(true);
    }

    /// "Back up now" for one target: handed to the uploader, which starts
    /// within a moment (backup/service.zig `executeLive`); `backupOverview`
    /// shows how it went. The caller frees the answer's name.
    pub fn requestBackup(self: *Node, allocator: std.mem.Allocator, target: []const u8) !backup_service.Started {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        const worker = self.offsite orelse return error.BackupNotConfigured;
        const result = try backup_service.executeLive(allocator, std.Io.Threaded.global_single_threaded.io(), worker, .{ .action = .run, .target = target }, null);
        return result.started.?;
    }

    /// The owner typed the recovery words of offsite target `name` back
    /// (backup/service.zig `confirmWords` saved it): the status says so now.
    pub fn confirmBackupWords(self: *Node, name: []const u8) void {
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        if (self.offsite) |worker| _ = worker.setWordsConfirmed(name);
    }

    /// The file this node's configuration came from: `reloadBackupTargets`
    /// reads it again when a front end changed the backup targets.
    pub fn rememberConfig(self: *Node, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        if (self.config_path) |old| self.allocator.free(old);
        self.config_path = owned;
    }

    /// The backup targets as the configuration file lists them now, applied
    /// while the node runs (`setBackupTargets`).
    pub fn reloadBackupTargets(self: *Node) !void {
        const path = self.config_path orelse return error.ConfigPathUnknown;
        var cfg = try config.parseConfig(self.allocator, path);
        defer cfg.deinit(self.allocator);
        try self.setBackupTargets(cfg.backup_targets);
    }

    /// Replaces the offsite targets while the node runs: the uploader stops
    /// (an upload under way ends at its next pack and is taken up again),
    /// and one for `targets` starts, keeping what was known about the
    /// targets that stay. No configured target: no uploader. On an error
    /// the old targets stay.
    pub fn setBackupTargets(self: *Node, targets: []const @import("backup/config.zig").Config) !void {
        const api = self.swarm_api;
        // No request of the local API is left on the old uploader.
        if (api) |server| server.setBackup(null);
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        // Handed back under the lock: `deinit` never frees an uploader the
        // API was just given.
        defer if (api) |server| server.setBackup(self.offsite);
        if (!self.offsite_hosted) return;
        const old = self.offsite;
        const next = try self.offsiteHost(targets);
        if (old) |worker| {
            worker.stop();
            if (next) |host| host.inherit(worker);
            worker.destroy();
        }
        self.offsite = next;
        if (next) |host| host.start() catch |err| {
            host.destroy();
            self.offsite = null;
            return err;
        };
    }

    /// An uploader for `targets`, not started; null when none is configured
    /// or the node has no swarm folder or store.
    fn offsiteHost(self: *Node, targets: []const @import("backup/config.zig").Config) !?*offsite_worker.Worker {
        const folder = self.swarm orelse return null;
        const store = self.store orelse return null;
        self.offsite_source = .{ .folder = folder, .store = store };
        const host = offsite_worker.Worker.create(self.allocator, targets, self.device_identity, self.trust_store, self.offsite_source.source(), store) catch |err| switch (err) {
            error.BackupNotConfigured => return null,
            else => return err,
        };
        host.setRoles(self.backupRoles());
        return host;
    }

    fn reloadBackupHook(ctx: *anyopaque) anyerror!void {
        const self: *Node = @ptrCast(@alignCast(ctx));
        return self.reloadBackupTargets();
    }

    fn markCleanupFailed(ctx: ?*anyopaque) void {
        const flag: *bool = @ptrCast(@alignCast(ctx.?));
        flag.* = true;
    }

    fn saveFolderHook(ctx: *anyopaque, arena: std.mem.Allocator, args: swarm_api.SaveRequest, cancel: *const std.atomic.Value(bool)) anyerror!swarm_api.SaveSummary {
        const self: *Node = @ptrCast(@alignCast(ctx));
        const plan = try self.planFolderCancelable(arena, .{ .swarm = args.dir }, cancel);
        var cleanup_failed = false;
        const result = self.saveFolder(self.allocator, plan, args.to, .{
            .ctx = &cleanup_failed,
            .on_cleanup_failed = markCleanupFailed,
            .cancel = cancel,
        }) catch |err| {
            // The caller must know `to` may still hold part of the copy.
            if (cleanup_failed) {
                std.debug.print("folder save to {s} failed ({s}) and left partial output\n", .{ args.to, @errorName(err) });
                return error.CleanupFailed;
            }
            return err;
        };
        defer result.deinit(self.allocator);
        const paths = try arena.alloc([]const u8, result.failed_paths.len);
        for (paths, result.failed_paths) |*out, path| out.* = try arena.dupe(u8, path);
        return .{
            .files = result.files_saved,
            .bytes = result.bytes,
            .failed = result.failed,
            .failed_paths = paths,
            .first_error = if (result.first_error) |err| @errorName(err) else null,
        };
    }

    /// Binds the listener and returns. The accept and
    /// maintenance threads run on their own. `running` must stay alive until
    /// stopListener() returns: the accept loop polls it.
    pub fn listen(self: *Node, running: *std.atomic.Value(bool), cfg: config.Config) !void {
        try self.configureWebDav(cfg.webdav);
        errdefer self.stopWebDavService();
        try self.connection_manager.start();
        try self.connection_manager.listen(cfg, running);
        if (self.swarm_api) |api| api.setSave(.{ .ctx = self, .saveFn = saveFolderHook });
        if (self.keeper) |k| k.start() catch |err| std.debug.print("keeper: thread not started: {any}\n", .{err});
        // Every node with a target hosts the worker; which targets upload
        // is its policy, from the backup roles (changed while running).
        self.offsite_mutex.lock();
        defer self.offsite_mutex.unlock();
        self.offsite_hosted = true;
        if (self.swarm_api) |api| api.setReload(.{ .ctx = self, .reloadFn = reloadBackupHook });
        if (self.offsite == null) {
            if (try self.offsiteHost(cfg.backup_targets)) |host| {
                errdefer host.destroy();
                try host.start();
                self.offsite = host;
                if (self.swarm_api) |api| api.setBackup(host);
            }
        }
        if (self.store != null and self.cache_thread == null) {
            self.cache_running.store(true, .release);
            self.cache_thread = std.Thread.spawn(.{}, runCacheThread, .{self}) catch null;
        }
    }

    fn stopCacheThread(self: *Node) void {
        self.cache_running.store(false, .release);
        if (self.cache_thread) |t| t.join();
        self.cache_thread = null;
    }

    /// Marker in the cache directory: the one-time sort is done.
    const cache_sorted_marker = ".sorted-v1";
    /// Longest wait for a share that has no root and isn't being scanned.
    const cache_sort_wait_ns: u64 = 30 * std.time.ns_per_min;

    /// First collection after the start, then one every gc_interval_ms.
    const gc_first_ms: i64 = 60 * 1000;
    const gc_interval_ms: i64 = 5 * 60 * 1000;
    const gc_busy_retry_ms: i64 = 30 * 1000;
    const gc_busy_log_rounds = 10;
    /// Blocks this recent at the start of the round are spared.
    const gc_min_age_s: i64 = 10 * 60;

    /// The store's thread: sorts old blocks once, then collects the blocks
    /// of deleted files from time to time, until the node stops.
    fn runCacheThread(self: *Node) void {
        self.runCacheSort();
        var next = sync.monotonicMillis() + gc_first_ms;
        // A round walks every file held: only after a change (or an hour,
        // for blocks that were too young the last time).
        var last_gen: ?u64 = null;
        var last_run: i64 = 0;
        var busy_rounds: usize = 0;
        while (self.cache_running.load(.acquire)) {
            const now = sync.monotonicMillis();
            if (now >= next) {
                next = now + gc_interval_ms;
                const gen = if (self.swarm) |f| f.changeGeneration() else 0;
                if (last_gen == null or last_gen.? != gen or now - last_run >= 60 * 60 * 1000) {
                    const result: ?CollectionResult = self.collectGarbage() catch |err| blk: {
                        if (err != error.Stopped and err != error.CorruptBlock)
                            std.debug.print("store: collecting deleted files' blocks failed: {any}\n", .{err});
                        break :blk null;
                    };
                    // Put off (a write open, or the folder or shares changed
                    // during the mark) round after round: say so once.
                    if (result == .busy or result == .skipped) {
                        if (busy_rounds < gc_busy_log_rounds) {
                            busy_rounds += 1;
                            if (busy_rounds == gc_busy_log_rounds)
                                std.debug.print("store: collection keeps being put off by writes or changes\n", .{});
                        }
                    } else if (result == .ran or result == .ran_retry_soon) { // ran: the streak is over
                        if (busy_rounds == gc_busy_log_rounds)
                            std.debug.print("store: collection runs again\n", .{});
                        busy_rounds = 0;
                    }
                    if (result) |completed| {
                        switch (completed) {
                            .ran => {
                                last_gen = gen;
                                last_run = now;
                            },
                            .busy => next = now + gc_busy_retry_ms,
                            .skipped, .not_ready => {
                                last_gen = null;
                                next = now + gc_busy_retry_ms;
                            },
                            .ran_retry_soon => {},
                        }
                    }
                }
            }
            sync.sleep(500 * std.time.ns_per_ms);
        }
    }

    /// skipped: the roots moved during the mark; not_ready: the roots can't
    /// be told yet (a sync or a share's first scan is awaited, logged apart).
    pub const CollectionResult = enum { skipped, not_ready, busy, ran, ran_retry_soon };

    /// Deletes the blocks no file needs any more: those of files deleted
    /// from the swarm folder (here or on another device) and of replaced
    /// versions, kept or cached, and their kept thumbnails. Keeps every live
    /// swarm file's blocks this device holds (whoever wrote it), files
    /// deleted here a moment ago (undo), and the shares' blocks. Skipped
    /// while a share is being indexed or the folder hasn't pulled yet: a
    /// partial list would delete blocks that are still wanted.
    pub fn collectGarbage(self: *Node) !CollectionResult {
        return self.collectGarbageBeforeClaim(null);
    }

    fn collectGarbageBeforeClaim(self: *Node, comptime beforeClaim: ?fn (*Node) anyerror!void) !CollectionResult {
        const store = self.store orelse return .skipped;
        const swarm = self.swarm orelse return .skipped;
        const cutoff_s = sync.timestamp() - gc_min_age_s;
        if (store.hasWriters()) return .busy;
        var taken = try fs.live_set.LiveSet.take(self.allocator, swarm, self.shares, cutoff_s);
        const reason: ?fs.live_set.LiveSet.Reason = switch (taken) {
            .not_ready => |r| r,
            .ready => null,
        };
        const missing = reason == .share_without_root;
        if (missing != self.gc_missing_share_roots.swap(missing, .monotonic)) {
            std.debug.print("store: {s}\n", .{if (missing)
                "collection paused because a share has no root"
            else
                "all shares have roots"});
        }
        // The swarm folder is only asked once the shares are ready.
        if (reason != .share_without_root and reason != .share_indexing) {
            const waiting = reason == .waiting_for_sync;
            if (waiting != self.gc_waiting_for_sync.swap(waiting, .monotonic)) {
                std.debug.print("store: {s}\n", .{if (waiting)
                    "collection waits for a sync with another device"
                else
                    "collection can resume after sync"});
            }
        }
        if (reason != null) return .not_ready;
        const live = &taken.ready;
        defer live.deinit();

        var keep: storage.dag.walk.CidSet = .empty;
        defer keep.deinit(self.allocator);
        try storage.dag.walk.markLive(self.allocator, store, live.swarm_roots, live.share_roots, &keep, &self.cache_running);
        var candidates = try store.collectCandidates(&keep, &self.cache_running);
        defer candidates.deinit(store.allocator);
        if (beforeClaim) |hook| try hook(self);
        if (!store.tryBeginCollect()) return .busy;
        defer store.endCollect();
        const sweep_cutoff_s = live.sweepCutoff() orelse return .skipped;
        const freed = try store.sweepCandidates(&candidates, sweep_cutoff_s, &self.cache_running);
        if (!self.cache_running.load(.acquire)) return error.Stopped;
        const thumbs_gone = if (self.thumbs) |t| t.store.sweepKept(&live.file_roots) catch 0 else 0;
        if (freed.blocks > 0 or thumbs_gone > 0)
            std.debug.print("store: freed {d} blocks ({d} bytes) and {d} thumbnails of deleted files\n", .{ freed.blocks, freed.bytes, thumbs_gone });
        return if (live.sparing_recent) .ran_retry_soon else .ran;
    }

    fn runCacheSort(self: *Node) void {
        const store = self.store orelse return;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (store.cache_dir.statFile(io, cache_sorted_marker, .{})) |_| return else |_| {}
        var waited: u64 = 0;
        const step = 100 * std.time.ns_per_ms;
        // A share's parent blocks are known once its first scan is done. A
        // scan still running is waited for however long it takes (a media
        // disk hashes for hours): sorting meanwhile would move the blocks it
        // writes. Only a share that never gets a root (its folder is gone) is
        // given up on, after cache_sort_wait_ns.
        while (true) : (waited += step) {
            switch (self.sharesState()) {
                .scanned => break,
                .indexing => {},
                .missing_roots => if (waited >= cache_sort_wait_ns) break,
            }
            if (!self.cache_running.load(.acquire)) return;
            sync.sleep(step);
        }
        if (!self.cache_running.load(.acquire)) return;
        self.sortLegacyCache(store) catch |err| {
            std.debug.print("cache: sorting old blocks failed: {any}\n", .{err});
            return;
        };
        if (store.cache_dir.createFile(io, cache_sorted_marker, .{})) |f| f.close(io) else |_| {}
    }

    fn sharesState(self: *Node) enum { scanned, indexing, missing_roots } {
        const shares = self.shares orelse return .scanned;
        const snap = shares.snapshot(self.allocator) catch return .indexing;
        defer fs.ShareIndex.freeSnapshot(self.allocator, snap);
        var missing = false;
        for (snap) |sh| {
            if (sh.indexing) return .indexing;
            if (sh.root == null) missing = true;
        }
        return if (missing) .missing_roots else .scanned;
    }

    /// Blocks stored before the read cache existed sit with the kept ones.
    /// Keeps what this device is responsible for (its shares' parent and dir
    /// blocks, swarm folder files it wrote or backed up) and moves the rest,
    /// blocks fetched only to be read, into the read cache.
    fn sortLegacyCache(self: *Node, store: *storage.engine.StorageEngine) !void {
        var keep: storage.dag.walk.CidSet = .empty;
        defer keep.deinit(self.allocator);
        if (self.shares) |shares| {
            const snap = try shares.snapshot(self.allocator);
            defer fs.ShareIndex.freeSnapshot(self.allocator, snap);
            for (snap) |sh| if (sh.root) |r| try storage.dag.walk.addStoredReachable(self.allocator, store, &r, &keep);
        }
        if (self.swarm) |swarm| {
            const roots = try swarm.keptRoots(self.allocator);
            defer self.allocator.free(roots);
            for (roots) |*r| try storage.dag.walk.addStoredReachable(self.allocator, store, r, &keep);
        }
        const moved = try store.demoteExcept(&keep);
        std.debug.print("cache: moved {d} blocks ({d} bytes) read from other devices into the read cache\n", .{ moved.blocks, moved.bytes });
    }

    /// Stops the listener and closes every session, joining the listener's
    /// threads. Request handlers may still be finishing; deinit waits for
    /// them. Stopping is not undone here: a later listen() fails with
    /// ManagerStopping until the connection manager can restart.
    pub fn stopListener(self: *Node) void {
        self.stopWebDavService();
        self.offsite_mutex.lock();
        self.offsite_hosted = false;
        if (self.offsite) |worker| worker.stop();
        self.offsite_mutex.unlock();
        self.stopCacheThread();
        if (self.keeper) |k| k.stop();
        self.bootstrap_running.store(false, .release);
        self.connection_manager.stop();
    }

    pub fn bootstrap(self: *Node, peer_urls: [][]const u8, swarm_key: []const u8) !void {
        if (self.bootstrap_thread) |t| {
            // Signal stop
            self.bootstrap_running.store(false, .release);
            t.join();
            self.bootstrap_thread = null;
        }
        // Set for the new thread. stopListener() and run() clear it, so this
        // also covers a node that stopped before its first bootstrap.
        self.bootstrap_running.store(true, .release);

        self.bootstrap_thread = try std.Thread.spawn(.{}, runBootstrap, .{ self, peer_urls, swarm_key });
    }

    fn runBootstrap(self: *Node, peer_urls: [][]const u8, swarm_key: []const u8) void {
        defer self.setDiscoveryPhase(.waiting);
        self.setDiscoveryPhase(.bootstrapping);
        for (peer_urls) |peer_url| {
            if (!self.bootstrap_running.load(.acquire)) return;
            self.connectBootstrapPeer(peer_url, swarm_key);
        }
        self.setDiscoveryPhase(.reconnecting);
        self.dialKnownPeers(swarm_key);

        std.debug.print("Bootstrap connections complete. Starting periodic peer discovery and maintenance...\n", .{});

        // 1. Initial Self-Lookup (Once)
        if (self.bootstrap_running.load(.acquire)) {
            std.debug.print("Starting initial self-lookup...\n", .{});
            self.discoverPeers();
            std.debug.print("Initial self-lookup complete. Routing table dump:\n", .{});
            {
                // Request handlers change the table under this mutex.
                self.discovery_node.mutex.lock();
                defer self.discovery_node.mutex.unlock();
                self.discovery_node.routing_table.dump();
            }
            self.setDiscoveryPhase(.maintaining);
            self.rememberPeers();
        }
        self.setDiscoveryPhase(.waiting);

        // 2. Keep finding devices. A personal swarm is a handful of devices
        // that come and go (a phone joins after this one started, a laptop
        // wakes up), and the one-time lookup above only saw who was there
        // then: look again every 30 s, which costs a few small requests.
        // Then the standard refresh of buckets nobody touched for an hour.
        var round: u32 = 0;
        var next_round_ns: u64 = round_ns;
        while (self.sleepUntilNextRound(next_round_ns)) : (round +%= 1) {
            // Cut off from every anchor (the relay, the bootstrap peers):
            // look again every few seconds, not every 30.
            defer next_round_ns = self.nextRoundNs();
            self.maintenanceRound(round, swarm_key);
            self.setDiscoveryPhase(.waiting);
        }
    }

    /// One pass of the bootstrap loop: reconnect, look up, remember, and on
    /// every other round the slower table and membership upkeep.
    fn maintenanceRound(self: *Node, round: u32, swarm_key: []const u8) void {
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
        self.setDiscoveryPhase(.reconnecting);
        self.dialKnownPeers(swarm_key);
        self.discoverPeers();
        self.setDiscoveryPhase(.maintaining);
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
    pub const DiscoveryPhase = enum { waiting, bootstrapping, reconnecting, looking_up, maintaining };
    pub const DiscoveryStatus = struct {
        phase: DiscoveryPhase = .waiting,
        completed_rounds: u32 = 0,
        last_finished_at: u64 = 0,
        last_failed: bool = false,
    };

    pub fn discoveryStatus(self: *Node) DiscoveryStatus {
        self.discovery_status_mutex.lock();
        defer self.discovery_status_mutex.unlock();
        return self.discovery_status;
    }

    fn setDiscoveryPhase(self: *Node, phase: DiscoveryPhase) void {
        self.discovery_status_mutex.lock();
        defer self.discovery_status_mutex.unlock();
        self.discovery_status.phase = phase;
    }

    fn discoverPeers(self: *Node) void {
        self.setDiscoveryPhase(.looking_up);
        var failed = false;
        self.discovery_node.lookup(self.connection_manager.node_id) catch |err| {
            std.debug.print("Peer lookup error: {any}\n", .{err});
            failed = true;
        };
        // The phase stays: the caller moves on to the next step.
        self.discovery_status_mutex.lock();
        defer self.discovery_status_mutex.unlock();
        self.discovery_status.completed_rounds +%= 1;
        self.discovery_status.last_finished_at = nowSeconds();
        self.discovery_status.last_failed = failed;
    }

    const Redial = struct { at_ms: i64, failures: u8 };
    /// The maintenance round, and the faster one while no anchor answers.
    const round_ns: u64 = 30 * std.time.ns_per_s;
    const cut_off_round_ns: u64 = 5 * std.time.ns_per_s;
    /// An anchor that doesn't answer is tried again at least this often.
    const anchor_redial_max_ms: i64 = 10 * std.time.ms_per_s;

    /// How long until the next maintenance round. Cut off from every
    /// anchor: fast at first (a network switch, a relay restarting), then
    /// slower, so a relay that is gone for good doesn't keep a phone awake;
    /// with no network at all, nothing is gained by trying sooner.
    fn nextRoundNs(self: *Node) u64 {
        if (!self.cutOffFromAnchors()) {
            self.cut_off_since_ms = null;
            return round_ns;
        }
        var addrs: [4]net.compat.Address = undefined;
        if (net.local_addrs.list(&addrs, 0) == 0) return round_ns;
        const now = sync.monotonicMillis();
        const since = self.cut_off_since_ms orelse blk: {
            self.cut_off_since_ms = now;
            break :blk now;
        };
        const cut_off_ms = now - since;
        if (cut_off_ms < 2 * std.time.ms_per_min) return cut_off_round_ns;
        if (cut_off_ms < 5 * std.time.ms_per_min) return 15 * std.time.ns_per_s;
        return round_ns;
    }

    /// Has anchors and no connection to any of them.
    fn cutOffFromAnchors(self: *Node) bool {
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

    /// Connects to every remembered device (all its addresses, LAN first,
    /// then Tailscale, then public) and pings it, which refreshes both
    /// sides' routing tables and addresses. A connected device costs one
    /// ping; one that doesn't answer is tried again later and later (30 s
    /// up to 5 min).
    fn dialKnownPeers(self: *Node, swarm_key: []const u8) void {
        const now = sync.monotonicMillis();
        const entries = self.allocator.dupe(net.discovery.known_peers.Entry, self.known_peers.entries.items) catch return;
        defer self.allocator.free(entries);
        self.pruneRedial(entries);
        for (entries) |e| {
            if (!self.bootstrap_running.load(.acquire)) return;
            if (e.id.eql(self.connection_manager.node_id)) continue;
            if (self.redial.get(e.id)) |r| if (r.at_ms > now) continue;
            // Reached only through a relay: try a direct connection again,
            // or relays can't reach that device from outside (they don't
            // chain). Failing keeps the relayed one and costs no backoff.
            if (self.connection_manager.onlyRelayed(e.id)) {
                if (self.connection_manager.connectDirect(e.slice(), swarm_key, e.id)) |direct| {
                    std.debug.print("bootstrap: {x} reached directly (was relayed)\n", .{e.id.bytes[0..4]});
                    direct.deinit();
                } else |_| if (self.connection_manager.existingConnection(e.id)) |relayed| {
                    // Still only through the relay: ping it like any other,
                    // or it goes idle and is closed after five minutes.
                    defer relayed.deinit();
                    self.discovery_node.ping(relayed) catch {};
                }
                continue;
            }
            // An anchor (the relay this device goes through) is tried at
            // once, whatever the connection manager's backoff says.
            const anchor = self.discovery_node.isAnchor(e.id);
            if (anchor) self.connection_manager.clearBackoff(e.id);
            const conn = self.connection_manager.connectToPeerMulti(e.slice(), swarm_key, e.id) catch {
                const failures = if (self.redial.get(e.id)) |r| r.failures +| 1 else 1;
                const backoff_ms = @min(@as(i64, 30_000) << @intCast(@min(failures - 1, 4)), 5 * 60_000);
                const wait_ms = if (anchor) @min(backoff_ms, anchor_redial_max_ms) else backoff_ms;
                self.redial.put(self.allocator, e.id, .{ .at_ms = now + wait_ms, .failures = failures }) catch {};
                continue;
            };
            defer conn.deinit();
            const was_lost = self.redial.remove(e.id);
            self.discovery_node.ping(conn) catch {};
            if (anchor and was_lost) {
                // Back in touch with a relay after losing it: every device
                // that failed meanwhile failed because this one was cut
                // off. Try them all again now.
                std.debug.print("bootstrap: anchor {x} back; retrying every device\n", .{e.id.bytes[0..4]});
                self.redial.clearRetainingCapacity();
                self.connection_manager.clearAllBackoff();
                self.discovery_node.forgetRelayMisses();
                if (self.block_manager.fetcher) |*f| f.clearAllBackoff();
            }
        }
    }

    /// Keeps redial state only for devices still in `entries`, so the map
    /// cannot outgrow the list it is keyed from. On allocation failure the
    /// old map stays as it is.
    fn pruneRedial(self: *Node, entries: []const net.discovery.known_peers.Entry) void {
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
    fn rememberPeers(self: *Node) void {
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
        if (changed) self.known_peers.save() catch |err| std.debug.print("Saving known devices failed: {any}\n", .{err});
    }

    /// Sleeps until the next maintenance round: `total_ns`, or sooner when a
    /// connection closed (a network switch, a frozen app's sockets, a relay
    /// gone), so devices come back in seconds. At least 3 s between rounds.
    /// Returns whether bootstrapping is still running.
    fn sleepUntilNextRound(self: *Node, total_ns: u64) bool {
        const min_ns = 3 * std.time.ns_per_s;
        const sleep_chunk = 100 * std.time.ns_per_ms;
        const lost = self.connection_manager.lost.load(.monotonic);
        var elapsed: u64 = 0;
        while (elapsed < total_ns) : (elapsed += sleep_chunk) {
            if (!self.bootstrap_running.load(.acquire)) return false;
            if (elapsed >= min_ns and self.connection_manager.lost.load(.monotonic) != lost) break;
            sync.sleep(sleep_chunk);
        }
        return self.bootstrap_running.load(.acquire);
    }

    /// Sleeps up to `total_ns`, waking early when bootstrapping is cancelled.
    /// Returns whether bootstrapping is still running.
    fn sleepWhileBootstrapping(self: *Node, total_ns: u64) bool {
        const sleep_chunk = 100 * std.time.ns_per_ms;
        var elapsed: u64 = 0;
        while (elapsed < total_ns) : (elapsed += sleep_chunk) {
            if (!self.bootstrap_running.load(.acquire)) return false;
            sync.sleep(sleep_chunk);
        }
        return self.bootstrap_running.load(.acquire);
    }

    fn connectBootstrapPeer(self: *Node, peer_url: []const u8, swarm_key: []const u8) void {
        const address = parseBootstrapUrl(peer_url) orelse return;
        std.debug.print("Bootstrapping: Connecting to {s}...\n", .{peer_url});

        const max_attempts = 5;
        var attempts: usize = 0;
        while (attempts < max_attempts) : (attempts += 1) {
            if (!self.bootstrap_running.load(.acquire)) return;

            const conn = self.connection_manager.connectToPeer(address, swarm_key, null) catch |err| {
                if (attempts == max_attempts - 1) {
                    std.debug.print("Failed to connect to bootstrap peer {s} after {d} attempts: {any}\n", .{ peer_url, max_attempts, err });
                    return;
                }
                std.debug.print("Retry {d}/{d} for {s}: {any}\n", .{ attempts + 1, max_attempts, peer_url, err });
                if (!self.sleepWhileBootstrapping(1 * std.time.ns_per_s)) return;
                continue;
            };
            defer conn.deinit();

            std.debug.print("Successfully connected to bootstrap peer: {s}\n", .{peer_url});
            self.discovery_node.noteAnchor(conn.getRemoteNodeID());
            self.discovery_node.ping(conn) catch {};

            // Request AutoNAT dial-back
            self.discovery_node.checkReachability(conn) catch |err| {
                std.debug.print("AutoNAT request failed: {any}\n", .{err});
            };
            return;
        }
    }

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

/// A device was trusted through membership: the membership push tells the
/// swarm on the next ping (its digest changed); nothing else to do here.
fn membershipTrusted(_: *anyopaque, _: *const device.pairing.Ticket) void {}

/// The trust hook carries a DeviceID; membership hooks still use identity bytes.
fn trustMembershipRevoked(ctx: *anyopaque, device_id: net.id.DeviceID, transport_key: ?[32]u8) void {
    membershipRevoked(ctx, .{ .bytes = device_id.bytes }, transport_key);
}

/// A device was revoked: the connections authenticated as it close, and
/// its transport node ID (from its pinned transport key) stops being a
/// holder of anything and is forgotten. `device_id` is identity bytes (the
/// membership hooks' legacy type): only matched as a device, never used as
/// a transport ID.
fn membershipRevoked(ctx: *anyopaque, device_id: net.id.NodeID, transport_key: ?[32]u8) void {
    const bm: *cluster.BlockManager = @ptrCast(@alignCast(ctx));
    _ = bm.net.closeDevice(.{ .bytes = device_id.bytes });
    const tk = transport_key orelse return;
    const node_id = net.id.NodeID.fromPublicKey(tk);
    _ = bm.net.closePeer(node_id);
    // Forgotten from the devices this one remembers and redials too
    // (Node.rememberPeers drains this).
    bm.dht_node.noteRevoked(node_id);
    if (bm.holders) |*h| h.forget(node_id);
}

fn wakeKeeper(ctx: *anyopaque) void {
    const k: *cluster.keeper.Keeper = @ptrCast(@alignCast(ctx));
    k.wake();
}

/// What GET_NODE_INFO reports (node_info.zig), gathered on request.
pub const InfoProvider = struct {
    store: ?*storage.engine.StorageEngine,
    storage_path: []const u8,
    shares: ?*fs.ShareIndex,
    swarm: ?*fs.SwarmFolder,
    trust: *device.trust.Store,
    manager: *ConnectionManager,
    block_manager: *cluster.BlockManager,
    started_at: u64,
    /// This device sends its swarm backup to the archive target.
    deep_backup: std.atomic.Value(bool) = .init(false),

    pub fn info(self: *InfoProvider, allocator: std.mem.Allocator) !node_info.Info {
        const traffic = self.manager.trafficTotals();
        var out: node_info.Info = .{
            .version = .init(version),
            .platform = .init(node_info.platform()),
            .uptime_s = node_info.nowSeconds() -| self.started_at,
            .connections = std.math.lossyCast(u32, self.manager.getConnectionsCount()),
            .trusted = std.math.lossyCast(u32, self.trust.count()),
            .unmetered = net.local_addrs.onUnmeteredNetwork(),
            .bytes_sent = traffic.sent,
            .bytes_received = traffic.received,
        };
        if (fs.remote.knownPeers(self.block_manager, allocator)) |peers| {
            out.peers = std.math.lossyCast(u32, peers.len);
            allocator.free(peers);
        } else |_| {}
        if (node_info.disk(self.storage_path)) |d| {
            out.disk_total = d.total;
            out.disk_free = d.free;
        }
        if (self.store) |s| {
            if (s.keptUsage()) |k| {
                out.kept_bytes = k.bytes;
                out.kept_blocks = k.blocks;
            } else |_| {}
            const c = s.cacheStats();
            out.cache_bytes = c.bytes;
            out.cache_limit = c.limit orelse 0;
            out.quota = s.quota orelse 0;
        }
        if (self.shares) |index| {
            const snap = try index.snapshot(allocator);
            defer fs.ShareIndex.freeSnapshot(allocator, snap);
            out.shares = std.math.lossyCast(u32, snap.len);
            for (snap) |sh| {
                if (sh.scan_error != null) out.shares_failing += 1;
                if (sh.root == null or sh.indexing) out.shares_indexing += 1;
            }
        }
        if (self.swarm) |folder| {
            const st = folder.status();
            out.swarm_files = std.math.lossyCast(u32, st.entries);
            out.swarm_last_sync = st.last_sync;
            const b = folder.backupStatus();
            out.swarm_backup = b.enabled;
            out.deep_backup = b.enabled and self.deep_backup.load(.acquire);
            out.swarm_backed_up = std.math.lossyCast(u32, b.backed_up);
            out.swarm_unreachable = std.math.lossyCast(u32, b.unreachable_files);
        }
        return out;
    }

    fn infoErased(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *InfoProvider = @ptrCast(@alignCast(ctx));
        return node_info.encode(allocator, try self.info(allocator));
    }
};

test "Node.pruneRedial keeps state only for remembered devices" {
    const gpa = std.testing.allocator;
    var node: Node = undefined;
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

test "Node.rotateSwarmKey compiles" {
    std.testing.refAllDecls(Node);
    _ = &Node.rotateSwarmKey;
}

test "Node.collectGarbage skips open writes and retries recently deleted roots" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const manifest_path = try std.fs.path.join(allocator, &.{ path, "manifest.json" });
    defer allocator.free(manifest_path);
    var store = try storage.engine.StorageEngine.init(allocator, path);
    defer store.deinit();
    const swarm = try fs.SwarmFolder.create(allocator, testing.io, &store, .{ .bytes = [_]u8{1} ** 32 }, "Test", manifest_path);
    defer swarm.destroy();
    const live = (try swarm.putBytes("keep.txt", "keep", null)).cid;
    const deleted = (try swarm.putBytes("delete.txt", "delete", null)).cid;
    try swarm.remove("delete.txt");
    for ([_][32]u8{ live, deleted }) |cid| {
        try store.root_dir.setTimestamps(testing.io, &std.fmt.bytesToHex(cid, .lower), .{
            .modify_timestamp = .{ .new = .fromNanoseconds(0) },
        });
    }

    var node: Node = undefined;
    node.allocator = allocator;
    node.store = &store;
    node.swarm = swarm;
    node.shares = null;
    node.thumbs = null;
    node.cache_running = .init(true);
    node.gc_missing_share_roots = .init(false);
    node.gc_waiting_for_sync = .init(false);
    try testing.expectEqual(.not_ready, try node.collectGarbage());
    try testing.expect(node.gc_waiting_for_sync.load(.monotonic));
    try testing.expectEqual(.not_ready, try node.collectGarbage());
    swarm.reclaim_ready = true;
    {
        // If this enters the mark it will return Stopped.
        node.cache_running.store(false, .release);
        defer node.cache_running.store(true, .release);
        store.beginWrite();
        defer store.endWrite();
        try testing.expectEqual(.busy, try node.collectGarbage());
    }
    try testing.expectEqual(.ran_retry_soon, try node.collectGarbage());
    try testing.expect(!node.gc_waiting_for_sync.load(.monotonic));
    try testing.expect(store.has(&deleted));
    swarm.recent_deletes.items[0].at_ms -= fs.SwarmFolder.undo_grace_ms + 1;
    try testing.expectEqual(.ran, try node.collectGarbage());
    try testing.expect(!store.has(&deleted));
    try testing.expect(store.has(&live));
}

test "Node.collectGarbage rechecks shares and peer merges, and pins the scan cutoff" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "share", .default_dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const share_path = try std.fs.path.join(allocator, &.{ path, "share" });
    defer allocator.free(share_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ path, "manifest.json" });
    defer allocator.free(manifest_path);
    var store = try storage.engine.StorageEngine.init(allocator, path);
    defer store.deinit();
    const swarm = try fs.SwarmFolder.create(allocator, io, &store, .{ .bytes = @splat(1) }, "Test", manifest_path);
    defer swarm.destroy();
    swarm.reclaim_ready = true;
    const shares = try fs.ShareIndex.create(allocator, io, &store);
    defer shares.destroy();
    try shares.add("share", share_path);

    var node: Node = undefined;
    node.allocator = allocator;
    node.store = &store;
    node.swarm = swarm;
    node.shares = shares;
    node.thumbs = null;
    node.cache_running = .init(true);
    node.gc_missing_share_roots = .init(false);
    node.gc_waiting_for_sync = .init(false);

    const old = storage.block.Block.new("before the scan");
    const during = storage.block.Block.new("written during the scan");
    const published = storage.block.Block.new("written by a scan that published after the snapshot");
    // `during` is 30 s older than the scan's start: within the filesystem clock slack.
    for ([_]storage.block.Block{ old, during, published }, [_]i64{ 1, 10_000, 20_000 }) |block, mtime_s| {
        try store.put(block);
        try store.root_dir.setTimestamps(io, &std.fmt.bytesToHex(block.cid, .lower), .{
            .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, mtime_s) * std.time.ns_per_s) },
        });
    }

    const Interleave = struct {
        fn readdShare(n: *Node) !void {
            const index = n.shares.?;
            const snapshot = try index.snapshot(n.allocator);
            defer fs.ShareIndex.freeSnapshot(n.allocator, snapshot);
            try testing.expect(index.remove("share"));
            try index.add("share", snapshot[0].path);
        }

        fn mergePeer(n: *Node) !void {
            const peer: net.id.NodeID = .{ .bytes = @splat(2) };
            var manifest = fs.manifest.Manifest.init(n.allocator);
            defer manifest.deinit();
            _ = try manifest.edit("from-peer.txt", .{}, peer.bytes, "Peer");
            const bytes = try manifest.encode(n.allocator);
            defer n.allocator.free(bytes);
            try testing.expectEqual(@as(?usize, 1), n.swarm.?.mergePeerBytesForTest(bytes, peer));
        }

        fn startScan(n: *Node) !void {
            // Model a long-running scan whose first write is already old.
            const index = n.shares.?;
            index.mutex.lock();
            defer index.mutex.unlock();
            index.scan_started_s = 10_030;
        }

        fn finishLongScan(n: *Node) !void {
            // A rescan that started at 20_030 and publishes a new root
            // between the snapshot and the claim.
            const index = n.shares.?;
            const snapshot = try index.snapshot(n.allocator);
            defer fs.ShareIndex.freeSnapshot(n.allocator, snapshot);
            var dir = try std.Io.Dir.cwd().openDir(testing.io, snapshot[0].path, .{});
            defer dir.close(testing.io);
            try dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "changed" });
            index.scanner.progress = .{ .ctx = index, .reportFn = pinStart, .first_ns = 0, .interval_ns = 0 };
            index.rescanAll();
            const after = try index.snapshot(n.allocator);
            defer fs.ShareIndex.freeSnapshot(n.allocator, after);
            try testing.expect(!std.mem.eql(u8, &snapshot[0].root.?, &after[0].root.?));
        }

        fn pinStart(ctx: *anyopaque, _: fs.scan.Result) anyerror!void {
            const index: *fs.ShareIndex = @ptrCast(@alignCast(ctx));
            index.mutex.lock();
            defer index.mutex.unlock();
            index.scan_started_s = 20_030;
        }
    };
    try testing.expectEqual(.skipped, try node.collectGarbageBeforeClaim(Interleave.readdShare));
    try testing.expect(store.has(&old.cid));
    try testing.expectEqual(.skipped, try node.collectGarbageBeforeClaim(Interleave.mergePeer));
    try testing.expect(store.has(&old.cid));

    try testing.expectEqual(.ran, try node.collectGarbageBeforeClaim(Interleave.startScan));
    try testing.expect(!store.has(&old.cid));
    try testing.expect(store.has(&during.cid));
    shares.scan_started_s = null;
    // A new root no longer skips the round; the scan's blocks survive.
    try testing.expectEqual(.ran, try node.collectGarbageBeforeClaim(Interleave.finishLongScan));
    try testing.expect(!store.has(&during.cid));
    try testing.expect(store.has(&published.cid));
    try testing.expectEqual(.ran, try node.collectGarbage());
    try testing.expect(!store.has(&published.cid));
}

test "trust revocation queues only the pinned transport node" {
    const allocator = std.testing.allocator;
    var manager = ConnectionManager.initExplicit(allocator, .tcp, net.transport.noise.KeyPair.generate());
    defer manager.deinit();
    var dht = net.discovery.Node.init(allocator, &manager, "k" ** 32);
    defer dht.deinit();
    const bm = try cluster.BlockManager.init(allocator, .{ .network = &manager, .dht = &dht, .storage = null });
    defer bm.deinit();
    const identity = try device.identity.Identity.fromSeed([_]u8{0x68} ** 32);
    const transport_key = [_]u8{0x69} ** 32;
    trustMembershipRevoked(bm, net.id.DeviceID.fromPublicKey(identity.publicKey()), transport_key);
    var revoked: [net.discovery.Node.max_revoked_queue]net.id.NodeID = undefined;
    // The identity bytes match no transport ID: only the node is queued.
    try std.testing.expectEqualSlices(net.id.NodeID, &.{net.id.NodeID.fromPublicKey(transport_key)}, revoked[0..dht.takeRevoked(&revoked)]);
}

test "Node.saveFolder rollback deletes only the folder it created" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Flag = struct {
        fn set(ctx: ?*anyopaque) void {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            flag.* = true;
        }
    };
    var failed = false;
    const progress: Node.FolderProgress = .{ .ctx = &failed, .on_cleanup_failed = Flag.set };
    // Moved away and replaced while the copy ran: both are kept.
    try tmp.dir.createDir(testing.io, "out", .default_dir);
    const created = try tmp.dir.openDir(testing.io, "out", .{});
    const inode = (try created.stat(testing.io)).inode;
    created.close(testing.io);
    try tmp.dir.rename("out", tmp.dir, "moved", testing.io);
    try tmp.dir.createDir(testing.io, "out", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out/keep.txt", .data = "mine" });
    Node.rollbackFolder(testing.io, tmp.dir, "out", inode, progress);
    try testing.expect(failed);
    _ = try tmp.dir.statFile(testing.io, "out/keep.txt", .{});
    // Still the folder it created: deleted, no failure reported.
    failed = false;
    const moved = try tmp.dir.openDir(testing.io, "moved", .{});
    const moved_inode = (try moved.stat(testing.io)).inode;
    moved.close(testing.io);
    Node.rollbackFolder(testing.io, tmp.dir, "moved", moved_inode, progress);
    try testing.expect(!failed);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "moved", .{}));
}

test "Node.saveFolder copies the local tree, reports a failed file and refuses unsafe output" {
    const testing = std.testing;
    const Fixture = @import("fs/test_fixture.zig").Fixture(fs.SwarmFolder);
    var fixture: Fixture = undefined;
    try fixture.open(8, "Desk");
    defer fixture.close();

    var network: cluster.fetcher.FakeNet = .{ .peers = &.{} };
    var manager: cluster.BlockManager = undefined;
    manager.fetcher = cluster.fetcher.Fetcher.init(&fixture.store, network.transport());
    manager.holders = null;
    var discovery: DiscoveryNode = undefined;
    discovery.trust_store = null;
    manager.dht_node = &discovery;

    var node: Node = undefined;
    node.store = &fixture.store;
    node.swarm = fixture.folder;
    _ = try fixture.folder.putBytes("Trip/notes/week.txt", "hello", null);
    try fixture.folder.makeDir("Trip", "empty");
    fixture.folder.block_manager = &manager;
    const a = testing.allocator;
    node.allocator = a;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const plan = try node.planFolder(aa, .{ .swarm = "Trip" });
    try testing.expectEqual(@as(u64, 5), plan.total_bytes);

    const files = try aa.alloc(Node.PlannedFile, 2);
    files[0] = .{
        .rel_path = "too-big.txt",
        .size = 4,
        .source = plan.files[0].source,
    };
    files[1] = plan.files[0];
    const output = try std.fs.path.join(aa, &.{ fixture.dir, "copy" });
    const result = try node.saveFolder(a, .{ .files = files, .dirs = plan.dirs, .total_bytes = 9 }, output, .{});
    defer result.deinit(a);
    try testing.expectEqual(@as(u32, 1), result.files_saved);
    try testing.expectEqual(@as(u64, 5), result.bytes);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expectEqual(error.FileTooLarge, result.first_error.?);
    try testing.expectEqualStrings("too-big.txt", result.failed_paths[0]);
    const content = try fixture.tmp.dir.readFileAlloc(testing.io, "copy/notes/week.txt", aa, .limited(32));
    try testing.expectEqualStrings("hello", content);
    try testing.expectEqual(.directory, (try fixture.tmp.dir.statFile(testing.io, "copy/empty", .{})).kind);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "copy/too-big.txt", .{}));
    try testing.expectError(error.PathAlreadyExists, node.saveFolder(a, plan, output, .{}));

    const unsafe = try std.fs.path.join(aa, &.{ fixture.dir, "unsafe" });
    files[0].rel_path = "../outside";
    try testing.expectError(error.InvalidName, node.saveFolder(a, .{ .files = files, .total_bytes = 9 }, unsafe, .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "unsafe", .{}));

    const hook_output = try std.fs.path.join(aa, &.{ fixture.dir, "hook-copy" });
    const cancel = std.atomic.Value(bool).init(false);
    const summary = try Node.saveFolderHook(&node, aa, .{ .dir = "Trip", .to = hook_output }, &cancel);
    try testing.expectEqual(@as(u32, 1), summary.files);
    try testing.expectEqual(@as(u32, 0), summary.failed);
    try testing.expectEqualStrings("hello", try fixture.tmp.dir.readFileAlloc(testing.io, "hook-copy/notes/week.txt", aa, .limited(32)));
}

test "Node.saveFolder keeps siblings after collisions and short files and reuses its buffer" {
    const testing = std.testing;
    const Fixture = @import("fs/test_fixture.zig").Fixture(fs.SwarmFolder);
    var fixture: Fixture = undefined;
    try fixture.open(8, "Desk");
    defer fixture.close();
    const content = try fixture.folder.putBytes("content", "hello", null);
    const empty = try fixture.folder.putBytes("empty", "", null);

    var network: cluster.fetcher.FakeNet = .{ .peers = &.{} };
    var manager: cluster.BlockManager = undefined;
    manager.fetcher = cluster.fetcher.Fetcher.init(&fixture.store, network.transport());
    manager.holders = null;
    var discovery: DiscoveryNode = undefined;
    discovery.trust_store = null;
    manager.dht_node = &discovery;
    fixture.folder.block_manager = &manager;

    const a = testing.allocator;
    var node: Node = undefined;
    node.store = &fixture.store;
    node.swarm = fixture.folder;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const author = fixture.folder.self_id.bytes;
    const source: Node.FileSource = .{ .swarm = .{ .cid = content.cid, .author = author } };
    const empty_source: Node.FileSource = .{ .swarm = .{ .cid = empty.cid, .author = author } };
    const output = try std.fs.path.join(aa, &.{ fixture.dir, "copy" });
    var allocations = std.testing.FailingAllocator.init(a, .{});
    const copy_allocator = allocations.allocator();
    const result = try node.saveFolder(copy_allocator, .{
        .files = &.{
            .{ .rel_path = "short", .source = source, .size = 6 },
            .{ .rel_path = "a", .source = source, .size = 5 },
            .{ .rel_path = "a/b", .source = source, .size = 5 },
            .{ .rel_path = "empty", .source = empty_source, .size = 0 },
        },
        .dirs = &.{ "a/subdir", "empty-dir" },
        .total_bytes = 16,
    }, output, .{});
    defer result.deinit(copy_allocator);
    // The buffer dominates allocations for these tiny files.
    try testing.expect(allocations.allocated_bytes < 2 * Node.save_chunk_size);
    try testing.expectEqual(@as(u32, 2), result.files_saved);
    try testing.expectEqual(@as(u32, 4), result.files_attempted);
    try testing.expectEqual(@as(u64, 5), result.bytes);
    try testing.expectEqual(@as(u32, 3), result.failed);
    try testing.expectEqual(error.FileIncomplete, result.first_error.?);
    try testing.expectEqualStrings("short", result.failed_paths[0]);
    try testing.expectEqualStrings("a/b", result.failed_paths[1]);
    try testing.expectEqualStrings("a/subdir", result.failed_paths[2]);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "copy/short", .{}));
    try testing.expectEqualStrings("hello", try fixture.tmp.dir.readFileAlloc(testing.io, "copy/a", aa, .limited(32)));
    try testing.expectEqual(@as(u64, 0), (try fixture.tmp.dir.statFile(testing.io, "copy/empty", .{})).size);
    try testing.expectEqual(.directory, (try fixture.tmp.dir.statFile(testing.io, "copy/empty-dir", .{})).kind);

    const partial_output = try std.fs.path.join(aa, &.{ fixture.dir, "partial" });
    const partial = try node.saveFolder(a, .{
        .files = &.{.{ .rel_path = "a", .source = source, .size = 5 }},
        .dirs = &.{"a/subdir"},
        .total_bytes = 5,
    }, partial_output, .{});
    defer partial.deinit(a);
    try testing.expectEqual(@as(u32, 1), partial.files_saved);
    try testing.expectEqual(@as(u32, 1), partial.files_attempted);
    try testing.expectEqual(@as(u32, 1), partial.failed);
    try testing.expectEqualStrings("a/subdir", partial.failed_paths[0]);

    const single = try std.fs.path.join(aa, &.{ fixture.dir, "single" });
    try testing.expectError(error.FileIncomplete, node.saveFile(a, source, single, 6, .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "single", .{}));
}

test "Node.saveFolder reports the opened root identity once before copying entries" {
    const testing = std.testing;
    const Created = struct {
        parent: std.Io.Dir,
        calls: usize = 0,
        identity: u64 = 0,
        child_exists: bool = false,

        fn record(ctx: ?*anyopaque, identity: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.identity = identity;
            self.child_exists = if (self.parent.statFile(testing.io, "copy/child", .{})) |_| true else |_| false;
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = testing.allocator;
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(base);
    const output = try std.fs.path.join(a, &.{ base, "copy" });
    defer a.free(output);
    var created: Created = .{ .parent = tmp.dir };
    var node: Node = undefined;
    const result = try node.saveFolder(a, .{
        .files = &.{},
        .dirs = &.{"child"},
        .total_bytes = 0,
    }, output, .{ .ctx = &created, .on_created = Created.record });
    defer result.deinit(a);
    const root = try tmp.dir.openDir(testing.io, "copy", .{});
    defer root.close(testing.io);
    const st = try root.stat(testing.io);
    try testing.expectEqual(@as(usize, 1), created.calls);
    try testing.expectEqual(Node.inodeId(st.inode), created.identity);
    try testing.expect(!created.child_exists);
    try testing.expectEqual(.directory, (try root.statFile(testing.io, "child", .{})).kind);
}

test "Node.saveFolder reports skipped names without trying to create them" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const output = try std.fs.path.join(arena, &.{ base, "copy" });
    var node: Node = undefined;
    const result = try node.saveFolder(testing.allocator, .{
        .files = &.{},
        .dirs = &.{"empty"},
        .skipped = &.{"time:00"},
        .total_bytes = 0,
    }, output, .{});
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), result.files_attempted);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expectEqual(error.UnsupportedName, result.first_error.?);
    try testing.expectEqualStrings("time:00", result.failed_paths[0]);
    try testing.expectEqual(.directory, (try tmp.dir.statFile(testing.io, "copy/empty", .{})).kind);
}
