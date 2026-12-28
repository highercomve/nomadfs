//! Nomadfs Gui: an Oriel app for NomadFS.
//!
//! The page calls the functions in `Commands` with `invoke()` and receives
//! `Events` with `listen()`. The zig side reuses the mobile C ABI layer
//! (`nomadfs.mobile_api`), so the GUI, the phone bindings and the CLI all
//! run against the same core.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const nomadfs = @import("nomadfs");
const app = @import("oriel_app");
const commands = @import("commands.zig");
const downloads = @import("downloads.zig");
const tray = @import("tray.zig");
const appimage = @import("appimage.zig");
const background = @import("background.zig");
const media = @import("media.zig");
const updates = @import("updates.zig");
const notes_events = @import("notes_events.zig");
const notes = @import("notes_commands.zig");
const photos = @import("photos_commands.zig");

pub const std_options: std.Options = .{ .logFn = oriel.log.logFn };

/// No $HOME on Android: Oriel hands over the app's private dirs before
/// main runs; point the command layer at them.
fn initDataDirs() void {
    if (builtin.abi.isAndroid()) {
        const app_id = "com.foreachdeveloper.nomadfs";
        if (oriel.paths.appData(std.heap.page_allocator, .{ .name = app_id })) |dir| {
            commands.initAndroidDataDir(dir);
        } else |_| {}
    }
}

/// Events pushed from Zig to the page.
pub const Events = struct {
    /// While `updater_install` downloads (updates.zig).
    @"updater://progress": struct { downloaded: u64, total: ?u64 },
    /// While a download copies, and when it ends (downloads.zig).
    @"download://progress": downloads.Progress,
    /// The swarm's Notes/ changed after a sync (notes_events.zig).
    @"notes://changed": notes_events.Changed,
};

/// @atlas allow: the webview calls these by name
pub const Commands = struct {
    defaults: void = undefined,

    /// Everything that touches the node, the network or the disk runs on a
    /// worker thread: they share one lock, and a command waiting on it on
    /// the UI thread would freeze the window (node_open behind a share scan
    /// did, for 20 s on a phone). Only quick config-file reads stay inline.
    pub const async_commands = .{ "webdav_info", "webdav_set", "webdav_start", "webdav_stop", "webdav_restart", "invite_create", "invite_status", "invite_cancel", "invite_accept", "read_range", "mount_status", "mount_start", "mount_stop", "open_path", "pick_folder", "app_info", "node_open", "node_close", "node_state", "put_text", "get_text", "pair_ticket", "devices_list", "trust_device", "revoke_device", "shares_local", "share_add", "share_remove", "discovery_status", "remote_devices", "browse", "download", "swarm_list", "swarm_sync", "swarm_add_file", "swarm_add_folder", "swarm_upload_begin", "swarm_upload_chunk", "swarm_upload_finish", "swarm_upload_cancel", "swarm_mkdir", "swarm_delete", "swarm_delete_many", "swarm_rename", "swarm_move", "swarm_read_range", "swarm_download", "swarm_download_folder", "download_folder", "download_open_folder", "downloads_list", "download_cancel", "download_remove", "downloads_clear", "downloads_dir", "download_open", "downloads_open_folder", "download_read_range", "swarm_rotate_key", "keep_running_status", "keep_running_set", "open_app_settings", "swarm_backup_status", "offsite_status", "offsite_add", "offsite_remove", "offsite_run", "offsite_check", "offsite_words", "offsite_words_confirm", "swarm_backup_set", "swarm_copies_set", "accept_copies_set", "media_url", "about_info", "update_info", "notes_list", "note_read", "note_create", "note_from_share", "note_keep_both", "note_resolve_copy", "note_save", "note_rename", "note_move", "note_delete", "note_restore", "note_pin", "notes_search", "note_export", "cache_info", "cache_clear", "cache_set_limit", "share_backup_set", "backup_status", "file_details", "device_info", "photos_index", "photos_page" } ++ updates.Updater.async_commands;

    pub fn webdav_info(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.WebDavInfo {
        return commands.webDavInfo(gpa, args);
    }

    pub fn webdav_set(gpa: std.mem.Allocator, args: commands.WebDavArgs) !void {
        return commands.webDavSet(gpa, args);
    }

    pub fn webdav_start(gpa: std.mem.Allocator, args: commands.ListArgs) !void {
        return commands.webDavStart(gpa, args);
    }

    pub fn webdav_stop() void {
        commands.webDavStop();
    }

    pub fn webdav_restart(gpa: std.mem.Allocator, args: commands.ListArgs) !void {
        return commands.webDavRestart(gpa, args);
    }

    /// The Photos page (fs/photos.zig through photos_commands.zig).
    pub fn photos_index(gpa: std.mem.Allocator, args: photos.PhotosArgs) !photos.IndexView {
        return photos.index(gpa, args);
    }
    pub fn photos_page(gpa: std.mem.Allocator, args: photos.PhotosArgs) !nomadfs.fs.photos.WirePage {
        return photos.page(gpa, args);
    }

    /// The notes commands (fs/notes.zig through notes_commands.zig).
    pub fn notes_list(gpa: std.mem.Allocator) !notes.NotesList {
        return notes.list(gpa);
    }
    pub fn note_read(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteRead {
        return notes.read(gpa, args);
    }
    pub fn note_create(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteView {
        return notes.create(gpa, args);
    }
    pub fn note_from_share(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteView {
        return notes.fromShare(gpa, args);
    }
    pub fn note_save(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteResult {
        return notes.save(gpa, args);
    }
    pub fn note_rename(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteResult {
        return notes.rename(gpa, args);
    }
    pub fn note_move(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteView {
        return notes.move(gpa, args);
    }
    pub fn note_delete(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteDeleted {
        return notes.delete(gpa, args);
    }
    pub fn note_restore(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteView {
        return notes.restore(gpa, args);
    }
    pub fn note_pin(gpa: std.mem.Allocator, args: notes.NotesArgs) !void {
        return notes.pin(gpa, args);
    }
    pub fn notes_search(gpa: std.mem.Allocator, args: notes.NotesArgs) ![]nomadfs.fs.notes.Notes.Hit {
        return notes.search(gpa, args);
    }
    pub fn note_keep_both(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteView {
        return notes.keepBoth(gpa, args);
    }
    pub fn note_resolve_copy(gpa: std.mem.Allocator, args: notes.NotesArgs) !notes.NoteMerged {
        return notes.resolveCopy(gpa, args);
    }

    /// `invoke("note_export", { text })`: writes the text to a file the user
    /// picks in the system save dialog. False when they cancel.
    pub fn note_export(gpa: std.mem.Allocator, args: notes.NotesArgs) !bool {
        const path = try oriel.dialog.saveFile(gpa, .{ .title = "Export note" }) orelse return false;
        defer gpa.free(path);
        try oriel.dialog.writeFile(std.Io.Threaded.global_single_threaded.io(), path, args.text);
        return true;
    }

    /// `invoke("invite_create", { config_path })`: one-time invite code.
    pub fn invite_create(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.InviteInfo {
        return commands.inviteCreate(gpa, args);
    }

    /// `invoke("invite_status", { config_path })`.
    pub fn invite_status(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.InviteInfo {
        return commands.inviteStatus(gpa, args);
    }

    /// `invoke("invite_cancel")`.
    pub fn invite_cancel() void {
        commands.inviteCancel();
    }

    /// `invoke("invite_accept", { config_path, code })`: join with a code;
    /// returns the inviting device's name.
    pub fn invite_accept(gpa: std.mem.Allocator, args: commands.InviteAcceptArgs) ![]const u8 {
        return commands.inviteAccept(gpa, args);
    }

    /// `invoke("swarm_rotate_key", { config_path })`: a new swarm key for
    /// every reachable trusted device; returns who got it.
    pub fn swarm_rotate_key(gpa: std.mem.Allocator, args: commands.ListArgs) ![]commands.RotationEntry {
        return commands.swarmRotateKey(gpa, args);
    }

    /// `invoke("swarm_list", { dir })`: a folder of the swarm folder.
    pub fn swarm_list(gpa: std.mem.Allocator, args: commands.SwarmDirArgs) !commands.SwarmListing {
        return commands.swarmList(gpa, args);
    }

    /// `invoke("swarm_sync")`: pull changes from every device now.
    pub fn swarm_sync() !usize {
        return commands.swarmSync();
    }

    /// `invoke("swarm_add_file", { dir })`: pick a file and add it.
    /// Returns its name, or null when the picker was cancelled.
    pub fn swarm_add_file(gpa: std.mem.Allocator, args: commands.SwarmDirArgs) !?[]const u8 {
        const path = try oriel.dialog.openFile(gpa, .{ .title = "Add a file to the swarm folder" }) orelse return null;
        return try commands.swarmAddFile(gpa, args.dir, path);
    }

    /// `invoke("swarm_add_folder", { dir })`: pick a folder and add it with
    /// everything in it. Null when the picker was cancelled. Desktops only:
    /// Android's picker answers a tree URI, not a folder to read.
    pub fn swarm_add_folder(gpa: std.mem.Allocator, args: commands.SwarmDirArgs) !?commands.FolderAdded {
        if (builtin.abi.isAndroid()) return error.Unsupported;
        const folder = try oriel.dialog.openFolder(gpa, .{ .title = "Add a folder to the swarm folder" }) orelse return null;
        defer folder.deinit(gpa);
        return try commands.swarmAddFolder(args.dir, folder.id);
    }

    /// `invoke("swarm_upload_begin", { dir, name, size, mtime_ms, session? })`: an id
    /// for a file the page sends in pieces (picked or dropped).
    pub fn swarm_upload_begin(args: commands.UploadBeginArgs) !u64 {
        return commands.swarmUploadBegin(args);
    }

    /// `invoke("swarm_upload_chunk", { id, offset, data })`: base64, in order.
    pub fn swarm_upload_chunk(gpa: std.mem.Allocator, args: commands.UploadChunkArgs) !void {
        return commands.swarmUploadChunk(gpa, args);
    }

    /// `invoke("swarm_upload_finish", { id })`: into the swarm folder; its name.
    pub fn swarm_upload_finish(gpa: std.mem.Allocator, args: commands.UploadIdArgs) ![]const u8 {
        return commands.swarmUploadFinish(gpa, args);
    }

    /// `invoke("swarm_upload_cancel", { id })`.
    pub fn swarm_upload_cancel(args: commands.UploadIdArgs) void {
        commands.swarmUploadCancel(args);
    }

    /// `invoke("swarm_mkdir", { dir, name, session? })`.
    pub fn swarm_mkdir(args: commands.SwarmMkdirArgs) !void {
        return commands.swarmMkdir(args);
    }

    /// `invoke("swarm_delete", { path })`.
    pub fn swarm_delete(args: commands.SwarmPathArgs) !void {
        return commands.swarmDelete(args);
    }

    /// `invoke("swarm_delete_many", { paths })`: answers how many went.
    pub fn swarm_delete_many(args: commands.SwarmPathsArgs) !usize {
        return commands.swarmDeleteMany(args);
    }

    /// `invoke("swarm_move", { path, to_dir })`.
    pub fn swarm_move(gpa: std.mem.Allocator, args: commands.SwarmMoveArgs) !void {
        return commands.swarmMove(gpa, args);
    }

    /// `invoke("swarm_rename", { path, name })`.
    pub fn swarm_rename(args: commands.SwarmRenameArgs) !void {
        return commands.swarmRename(args);
    }

    /// `invoke("swarm_read_range", { cid, author_id, offset, len })`.
    pub fn swarm_read_range(gpa: std.mem.Allocator, args: commands.SwarmRangeArgs) ![]const u8 {
        return commands.swarmReadRange(gpa, args);
    }

    /// `invoke("swarm_download", "downloads_list", "download_cancel", "download_remove", "downloads_clear", "downloads_dir", "download_open", "downloads_open_folder", "download_read_range", { cid, author_id, name })`.
    pub fn swarm_download(gpa: std.mem.Allocator, args: downloads.SwarmArgs) !downloads.Info {
        return downloads.fromSwarm(gpa, args);
    }

    pub fn swarm_download_folder(gpa: std.mem.Allocator, args: downloads.SwarmFolderArgs) !downloads.Info {
        return downloads.folderFromSwarm(gpa, args);
    }

    pub fn download_folder(gpa: std.mem.Allocator, args: downloads.DeviceFolderArgs) !downloads.Info {
        return downloads.folderFromDevice(gpa, args);
    }

    pub fn download_open_folder(args: downloads.IdArgs) !void {
        return downloads.openDownloadFolder(args.id);
    }

    /// `invoke("downloads_list")`: every download, newest first.
    pub fn downloads_list(gpa: std.mem.Allocator) ![]downloads.Info {
        return downloads.list(gpa);
    }

    /// `invoke("download_cancel", { id })`.
    pub fn download_cancel(args: downloads.IdArgs) !void {
        return downloads.cancel(args.id);
    }

    /// `invoke("download_remove", { id, delete_file })`.
    pub fn download_remove(args: downloads.RemoveArgs) !void {
        return downloads.remove(args.id, args.delete_file);
    }

    /// `invoke("download_open", { id, mime })`: the saved file in another app.
    pub fn download_open(args: downloads.OpenArgs) !void {
        return downloads.open(args);
    }

    /// `invoke("downloads_open_folder")`: the folder in the file manager.
    pub fn downloads_open_folder() !void {
        return downloads.openFolder();
    }

    /// `invoke("downloads_dir")`: the folder downloads go to (created).
    pub fn downloads_dir(gpa: std.mem.Allocator) ![]const u8 {
        return downloads.folder(gpa);
    }

    /// `invoke("downloads_clear")`: forgets finished downloads (files stay).
    pub fn downloads_clear() void {
        downloads.clearFinished();
    }

    /// `invoke("download_read_range", { id, offset, len })`.
    pub fn download_read_range(gpa: std.mem.Allocator, args: downloads.RangeArgs) ![]const u8 {
        return downloads.readRange(gpa, args);
    }

    /// `invoke("read_range", { peer, cid, offset, len })`: base64 bytes of
    /// a remote file, for previews.
    pub fn read_range(gpa: std.mem.Allocator, args: commands.ReadRangeArgs) ![]const u8 {
        return commands.readRange(gpa, args);
    }

    /// `invoke("mount_status")`: whether mounting is supported and active.
    pub fn mount_status(gpa: std.mem.Allocator) !commands.MountStatus {
        return commands.mountStatus(gpa);
    }

    /// `invoke("mount_start", { path })`: mount every device's shares.
    pub fn mount_start(gpa: std.mem.Allocator, args: commands.MountArgs) !void {
        defer oriel.App.runOnMain(@as(?*anyopaque, null), refreshTray);
        return commands.mountStart(gpa, args);
    }

    /// `invoke("mount_stop")`.
    pub fn mount_stop() void {
        commands.mountStop();
        oriel.App.runOnMain(@as(?*anyopaque, null), refreshTray);
    }

    /// `invoke("open_path", { path })`: open in the file manager.
    pub fn open_path(gpa: std.mem.Allocator, args: commands.OpenPathArgs) !void {
        return commands.openPath(gpa, args);
    }

    /// `invoke("about_info", { config_path })`: versions, this build, this
    /// device and its storage, for the About section.
    pub fn about_info(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.AboutInfo {
        return commands.aboutInfo(gpa, args, @import("about"));
    }

    /// `invoke("file_details", { cid, peer | author_id })`: how a file is stored.
    pub fn file_details(gpa: std.mem.Allocator, args: commands.FileDetailsArgs) !commands.FileDetails {
        return commands.fileDetails(gpa, args);
    }

    /// `invoke("share_backup_set", { config_path, name, on })`.
    pub fn share_backup_set(gpa: std.mem.Allocator, args: commands.ShareBackupArgs) !void {
        return commands.shareBackupSet(gpa, args);
    }

    /// `invoke("backup_status")`: where each folder marked for backup is kept.
    pub fn backup_status(gpa: std.mem.Allocator) ![]commands.BackupStatus {
        return commands.backupStatus(gpa);
    }

    /// `invoke("cache_info", { config_path })`: the read cache's size and limit.
    pub fn cache_info(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.CacheInfo {
        return commands.cacheInfo(gpa, args);
    }

    /// `invoke("cache_clear", { config_path })`: empties the read cache.
    pub fn cache_clear(gpa: std.mem.Allocator, args: commands.ListArgs) !u64 {
        return commands.cacheClear(gpa, args);
    }

    /// `invoke("cache_set_limit", { config_path, limit_mb })`.
    pub fn cache_set_limit(gpa: std.mem.Allocator, args: commands.CacheLimitArgs) !void {
        return commands.cacheSetLimit(gpa, args);
    }

    /// `invoke("update_info")`: how this copy updates (updates.zig).
    pub fn update_info(gpa: std.mem.Allocator, io: std.Io) updates.Info {
        return updates.info(gpa, io);
    }
    /// `invoke("updater_check")`: { available, version }.
    pub const updater_check = updates.Updater.updater_check;
    /// `invoke("updater_install")`: downloads and swaps in the update.
    pub const updater_install = updates.Updater.updater_install;
    /// `invoke("updater_restart")`: restarts as the new version.
    pub const updater_restart = updates.Updater.updater_restart;

    /// `invoke("media_url", { kind, id, cid, size, name })`: where a
    /// `<video>`/`<audio>` streams a file from another device.
    pub fn media_url(gpa: std.mem.Allocator, args: media.UrlArgs) ![]const u8 {
        return media.url(gpa, args);
    }

    /// `invoke("swarm_backup_status", { config_path })`.
    pub fn swarm_backup_status(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.BackupInfo {
        return commands.swarmBackupStatus(gpa, args);
    }

    /// `invoke("offsite_status", { config_path })`: the offsite (S3) backup
    /// targets and how their uploads go.
    pub fn offsite_status(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.OffsiteInfo {
        return commands.offsiteStatus(gpa, args);
    }

    /// `invoke("offsite_add", { config_path, endpoint, region, bucket,
    /// prefix, storage_class, schedule, encrypt, access_key_id,
    /// secret_access_key })`: a new backup bucket.
    pub fn offsite_add(gpa: std.mem.Allocator, args: commands.OffsiteAddArgs) !commands.OffsiteChange {
        return commands.offsiteAdd(gpa, args);
    }

    /// `invoke("offsite_remove", { config_path, name })`: forget a backup
    /// bucket on this device; the bucket stays as it is.
    pub fn offsite_remove(gpa: std.mem.Allocator, args: commands.OffsiteNameArgs) !commands.OffsiteChange {
        return commands.offsiteRemove(gpa, args);
    }

    /// `invoke("offsite_run", { config_path, name })`: back up now.
    pub fn offsite_run(gpa: std.mem.Allocator, args: commands.OffsiteNameArgs) !commands.OffsiteRun {
        return commands.offsiteRun(gpa, args);
    }

    /// `invoke("offsite_check", { config_path, name })`: check the backup
    /// by listing the bucket; nothing is downloaded.
    pub fn offsite_check(gpa: std.mem.Allocator, args: commands.OffsiteNameArgs) !commands.OffsiteCheck {
        return commands.offsiteCheck(gpa, args);
    }

    /// `invoke("offsite_words", { config_path, name })`: the 24 recovery words.
    pub fn offsite_words(gpa: std.mem.Allocator, args: commands.OffsiteNameArgs) ![]const u8 {
        return commands.offsiteWords(gpa, args);
    }

    /// `invoke("offsite_words_confirm", { config_path, name })`: the words
    /// were typed back.
    pub fn offsite_words_confirm(gpa: std.mem.Allocator, args: commands.OffsiteNameArgs) !void {
        return commands.offsiteWordsConfirm(gpa, args);
    }

    /// `invoke("swarm_backup_set", { config_path, on })`: keep a copy of the
    /// whole swarm folder on this device.
    pub fn swarm_backup_set(gpa: std.mem.Allocator, args: commands.BackupArgs) !commands.BackupInfo {
        return commands.swarmBackupSet(gpa, args);
    }

    /// `invoke("deep_backup_set", { config_path, on })`: send the whole
    /// swarm backup to the archive (Glacier) target.
    pub fn deep_backup_set(gpa: std.mem.Allocator, args: commands.BackupArgs) !commands.BackupInfo {
        return commands.deepBackupSet(gpa, args);
    }

    /// `invoke("device_info", { peer? })`: a device's About and health,
    /// asked on demand.
    pub fn device_info(gpa: std.mem.Allocator, args: commands.DeviceInfoArgs) !commands.DeviceInfo {
        return commands.deviceInfo(gpa, args);
    }

    /// `invoke("swarm_copies_set", { config_path, copies })`: push
    /// new/updated swarm folder files to N peer devices.
    /// `invoke("accept_copies_set", { config_path, on })`: this device keeps
    /// copies of other devices' swarm files, or not.
    pub fn accept_copies_set(gpa: std.mem.Allocator, args: commands.AcceptCopiesArgs) !commands.BackupInfo {
        return commands.acceptCopiesSet(gpa, args);
    }

    pub fn swarm_copies_set(gpa: std.mem.Allocator, args: commands.SwarmCopiesArgs) !commands.BackupInfo {
        return commands.swarmCopiesSet(gpa, args);
    }

    /// `invoke("keep_running_status")`: Android's background mode.
    pub fn keep_running_status(gpa: std.mem.Allocator) !background.Status {
        _ = gpa;
        return background.status();
    }

    /// `invoke("keep_running_set", { on })`: start or stop running in the
    /// background (Android).
    pub fn keep_running_set(gpa: std.mem.Allocator, args: background.SetArgs) !background.Status {
        _ = gpa;
        return background.set(args);
    }

    /// `invoke("open_app_settings")`: the app's system settings page (Android).
    pub fn open_app_settings(gpa: std.mem.Allocator) !bool {
        _ = gpa;
        return background.openSettings();
    }

    /// `invoke("pick_folder")`: the system folder picker. Null when the
    /// user cancels.
    pub fn pick_folder(gpa: std.mem.Allocator) !?commands.PickedFolder {
        const folder = try oriel.dialog.openFolder(gpa, .{ .title = "Choose a folder to share" }) orelse return null;
        std.log.info("pick_folder: \"{s}\"", .{folder.id});
        return try commands.pickedFolder(gpa, folder.id, folder.name);
    }

    /// `invoke("app_info")`: how the zig side was built.
    pub fn app_info(_: std.mem.Allocator) struct {
        zig: []const u8,
        mode: []const u8,
        dev: bool,
        nomadfs_running: bool,
    } {
        return .{
            .zig = builtin.zig_version_string,
            .mode = @tagName(builtin.mode),
            .dev = app.build.dev != null,
            .nomadfs_running = commands.isRunning(),
        };
    }

    /// `invoke("ensure_config")`: creates the default config when missing.
    pub fn ensure_config(gpa: std.mem.Allocator) !commands.ConfigResult {
        return commands.ensureConfig(gpa);
    }

    /// `invoke("node_open", { config_path })`.
    pub fn node_open(gpa: std.mem.Allocator, args: commands.NodeOpenArgs) !void {
        try commands.nodeOpen(gpa, args);
    }

    /// `invoke("node_close")`.
    pub fn node_close() void {
        commands.nodeClose();
    }

    /// `invoke("node_state")`.
    pub fn node_state(gpa: std.mem.Allocator) !commands.NodeStateResult {
        return commands.nodeState(gpa);
    }

    /// `invoke("put_text", { text })` returns the CID.
    pub fn put_text(gpa: std.mem.Allocator, args: commands.PutTextArgs) ![]const u8 {
        return @import("commands.zig").putText(gpa, args);
    }

    /// `invoke("get_text", { cid })` returns the file contents.
    pub fn get_text(gpa: std.mem.Allocator, args: commands.GetTextArgs) ![]const u8 {
        return commands.getText(gpa, args);
    }

    /// `invoke("pair_ticket", { config_path, address })`.
    pub fn pair_ticket(gpa: std.mem.Allocator, args: commands.PairTicketArgs) !commands.PairTicketResult {
        return commands.pairTicket(gpa, args);
    }

    /// `invoke("devices_list", { config_path })`.
    pub fn devices_list(gpa: std.mem.Allocator, args: commands.ListArgs) ![]commands.DeviceEntry {
        return commands.devicesList(gpa, args);
    }

    /// `invoke("trust_device", { config_path, uri })`.
    pub fn trust_device(gpa: std.mem.Allocator, args: commands.TrustDeviceArgs) !void {
        return commands.trustDevice(gpa, args);
    }

    /// `invoke("revoke_device", { config_path, query })`.
    pub fn revoke_device(gpa: std.mem.Allocator, args: commands.RevokeDeviceArgs) !void {
        return commands.revokeDevice(gpa, args);
    }

    /// `invoke("shares_local")`: folders this device shares.
    pub fn shares_local(gpa: std.mem.Allocator) ![]commands.ShareInfo {
        return commands.sharesLocal(gpa);
    }

    /// `invoke("share_add", { config_path, name, path })`.
    pub fn share_add(gpa: std.mem.Allocator, args: commands.ShareAddArgs) !void {
        return commands.shareAdd(gpa, args);
    }

    /// `invoke("share_remove", { config_path, name })`.
    pub fn share_remove(gpa: std.mem.Allocator, args: commands.ShareRemoveArgs) !void {
        return commands.shareRemove(gpa, args);
    }

    /// `invoke("discovery_status")`: the local node's periodic peer lookup
    /// and the paired devices' state.
    pub fn discovery_status(gpa: std.mem.Allocator) !?commands.Discovery {
        return commands.discoveryStatus(gpa);
    }

    /// `invoke("remote_devices")`: reachable devices and their shares.
    pub fn remote_devices(gpa: std.mem.Allocator) ![]commands.RemoteDevice {
        return commands.remoteDevices(gpa);
    }

    /// `invoke("browse", { peer, cid })`: one directory of a device's share.
    pub fn browse(gpa: std.mem.Allocator, args: commands.BrowseArgs) ![]commands.BrowseEntry {
        return commands.browse(gpa, args);
    }

    /// `invoke("download", { peer, cid, name })`: fetch a file on demand.
    pub fn download(gpa: std.mem.Allocator, args: downloads.DeviceArgs) !downloads.Info {
        return downloads.fromDevice(gpa, args);
    }

    /// `invoke("join_info", { config_path })`: this device's name and address.
    pub fn join_info(gpa: std.mem.Allocator, args: commands.ListArgs) !commands.JoinInfo {
        return commands.joinInfo(gpa, args);
    }

    /// `invoke("set_nickname", { config_path, nickname })`.
    pub fn set_nickname(gpa: std.mem.Allocator, args: commands.NicknameArgs) !void {
        return commands.setNickname(gpa, args);
    }
};

/// Android's storage extension (all-files access, standard folders) is
/// callable from the page; other platforms have nothing to grant.
fn refreshTray(_: ?*anyopaque) void {
    tray.refresh();
}

/// SIGTERM/SIGINT/SIGHUP (kill, logout, Ctrl-C): unmount first so no
/// dead mount stays behind, then end the process.
fn onTerminate(sig: std.os.linux.SIG) callconv(.c) void {
    commands.emergencyUnmount();
    std.os.linux.exit_group(128 + @as(i32, @intCast(@intFromEnum(sig))));
}

/// macOS: the same for the WebDAV volume, which would otherwise stay
/// mounted with no server.
fn onTerminateDarwin(sig: std.posix.SIG) callconv(.c) void {
    commands.emergencyUnmount();
    std.c._exit(128 + @as(c_int, @intCast(@intFromEnum(sig))));
}

fn installExitHandlers() void {
    if (builtin.os.tag == .macos) {
        const action = std.posix.Sigaction{ .handler = .{ .handler = onTerminateDarwin }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for ([_]std.posix.SIG{ .TERM, .INT, .HUP }) |sig| std.posix.sigaction(sig, &action, null);
        return;
    }
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return;
    const action = std.os.linux.Sigaction{
        .handler = .{ .handler = onTerminate },
        .mask = std.os.linux.sigemptyset(),
        .flags = 0,
    };
    for ([_]std.os.linux.SIG{ .TERM, .INT, .HUP }) |sig| _ = std.os.linux.sigaction(sig, &action, null);
}

fn setup() !void {
    installExitHandlers();
    // Desktop: a tray icon keeps NomadFS (and its mount) running with the
    // window closed.
    tray.setup() catch |err| std.log.warn("tray unavailable: {any}", .{err});
    // Android: the notification's Stop button.
    background.setup();
    if (oriel.extensions.get("nomadfs.storage").available())
        oriel.extensions.expose("nomadfs.storage", .{ .methods = &.{ "status", "request", "info" } });
}

fn openFolder(path: [:0]const u8) void {
    oriel.App.openPath(path, "inode/directory");
}

/// The native video player (GtkVideo) on NVIDIA's driver: Oriel picks
/// GTK's GL renderer there (Vulkan runs out of device memory), but once
/// GStreamer's frames share that GL context the window stops presenting
/// frames: the page and the player freeze on screen while the app keeps
/// running (closing the viewer does nothing visible). The cairo renderer
/// plays the video and keeps the window drawing; the page arrives as shared
/// memory buffers there anyway (WEBKIT_DMABUF_RENDERER_FORCE_SHM). Set
/// before Oriel's own choice, which leaves a set GSK_RENDERER alone; the
/// user's own setting stays too.
fn nvidiaRenderer() void {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return;
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    };
    const nvidia = c.access("/proc/driver/nvidia", 0) == 0 or c.access("/sys/module/nvidia", 0) == 0;
    if (nvidia) _ = c.setenv("GSK_RENDERER", "cairo", 0);
}

/// Before the node closes: downloads and folder adds read through it for
/// long, and closing waits for them.
fn stopLongWork() void {
    downloads.cancelAll();
    commands.stopAdds();
}

pub fn main(init: std.process.Init) !u8 {
    appimage.keepInMemory();
    nvidiaRenderer();
    initDataDirs();
    commands.before_node_close = stopLongWork;
    commands.after_node_open = notes_events.subscribe;
    commands.open_folder = openFolder;
    // What Oriel allocates for the commands comes from the same heap as the
    // rest, not from libc's.
    var app_init = init;
    app_init.gpa = nomadfs.heap.forMain(init.gpa);
    return oriel.main(app_init, .{ .commands = Commands, .events = Events }, .{
        .app = app.build,
        // With a tray, closing the window hides it; Quit is in the tray.
        // Android: swiping it away from Recents hides it too, so running
        // in the background (background.zig) outlives the window.
        .window = .{ .title = "NomadFS", .width = 1200, .height = 800, .hide_on_close = tray.available or background.supported },
        .setup = setup,
    });
}
