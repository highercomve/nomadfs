# Changelog

All notable changes to NomadFS. Versions follow [Semantic Versioning](https://semver.org/);
before 1.0, a minor version may break compatibility.

## Unreleased

## 0.8.7 - 2026-12-28

Devices on 0.4.0 and later work together. The app stops at more kinds of memory mistakes instead of
running on with damaged memory.

### Changed

- Uses zigward 0.2.0 and Oriel 0.22.3, which brings the same zigward to the app: before, the app had
  0.1.1. It now also stops at two threads freeing the same memory and at writes to larger blocks
  after they were freed.

## 0.8.6 - 2026-12-28

Devices on 0.4.0 and later work together. Big shared files take less than half the memory, and a
file opened right after the app comes back waits for its device instead of failing.

### Changed

- The index of big shared files takes less than half the memory: a node sharing 1.4 TB of video went
  from 259 MB to 123 MB. Nothing changes on disk or between devices.

### Fixed

- Opening a file just after the app started, came back from the background or changed networks could
  fail at once, and its device was then not tried again for 30 seconds. For the first 10 seconds the
  app now keeps trying, and opening a file waits for its device.
- Linux: installing or updating with `install.sh` while the app was open crashed the app as it closed.
- Linux: the AppImage could crash and leave a dead mount behind when the system stopped it, with
  `systemctl stop` for example. It now closes cleanly, for 2 to 4 MB more memory.

### Added

- A preview that fails to load has a **Try again** button.

## 0.8.5 - 2026-12-27

Devices on 0.4.0 and later work together. Your devices find each other again in about a second,
big shared folders need a fraction of the memory and CPU, and a phone in the background rests.

### Changed

- Devices come back in touch much faster after a start or a network change. Known devices are dialed
  at the same time instead of one after another, all of a device's addresses race each other, and a
  bootstrap peer that is down no longer holds up the rest. In a simulated swarm of 15 devices, 7 of
  them gone, reconnecting went from 37 s to under 1 s on the same network, and from 51 s to about 2 s
  through a relay. On macOS and Windows a device's own addresses are still tried one after another.
- Changing networks (Wi-Fi to mobile data, another Wi-Fi) is noticed within a second on Linux and
  Android, when the IPv4 address changes; the dead connections used to linger for up to a minute.
- The Android app starts its node before counting the phone's photo folders.
- Looking for new devices no longer waits for the ones that don't answer.
- An idle node with a big shared folder uses far less CPU and no longer writes to the disk: folders
  that didn't change are not stored again, and the pause between two looks at the shared folders grows
  with how long one takes (30 seconds as before for most, a few minutes for a million files, 10
  minutes at most). Changes in such a folder show up that much later on other devices.
- **Map** on the Browse page shows your paired devices at once, as *checking*, *connected* or
  *offline* with when they were last seen, instead of only the reachable ones.
- A node with a big shared folder is reachable seconds sooner after a start: its index is loaded once
  the node is up.
- Deleted files' blocks are collected after a file was deleted or replaced, not after every change,
  and at most a twentieth of the time. Freed space can take a few hours to come back on a device
  with a very large store.
- Android: with the app in the background, the phone rests. It looks for devices every two minutes
  instead of every 30 seconds, and the other devices, told at once, contact it that rarely too. It
  still answers right away. A phone that vanishes meanwhile shows as offline after up to 2.5 minutes.
  Changes in the swarm folder made on another device still reach it at once.
- Sharing a folder in the app answers at once; its files are listed when they have been looked at.
- The index of a shared folder takes about a seventh of the memory it did, and looking whether anything
  changed about half the CPU: with 300,000 files, 37 MB instead of 270 MB. Its scan cache on disk is a
  third of the size; the old one is taken over, nothing is hashed again.
- Background threads sleep until there is something to do instead of looking several times a second.
- The app no longer waits for a file being added, a sync or a large folder change before it answers
  anything else.

### Fixed

- The Browse page never stopped painting while devices were connected, at 12 % of a core on a desktop:
  the pulse on a device's icon started over with every check. It now plays once, when a device arrives.
- Cleaning up deleted files read the whole block store from disks with a large read-ahead: on a
  backup device, 81 GB in an hour. It now asks for a few KB per block.
- A shared folder with several hundred thousand files was read and hashed again on every start, for
  as long as that takes: its index was thrown away once it passed 64 MB.
- A shared folder or a large file in it could not be opened from other devices after a scan that failed
  (a full disk), until it changed or the node restarted. The files themselves were never touched.
- The memory of a folder that is no longer shared was only given back at the next start.
- Stopping or restarting the node no longer waits for a shared folder's scan to finish. Until it did,
  the app looked online and the device was unreachable.

### Added

- `zig build swarm-sim` times discovery and reconnection in a swarm of Docker nodes.

## 0.8.4 - 2026-12-25

Devices on 0.4.0 and later work together. The Browse page can now draw your devices as a live map,
and on macOS the mount and WebDAV work again.

### Added

- **Map** on the Browse page, next to **List**: the devices this one can reach, what the search for
  devices is doing right now, and a log of devices as they become reachable or go away. Pick a
  device on the map to open its shares.

### Changed

- NomadFS now allocates its memory with [zigward](https://github.com/highercomve/zigward) on Linux,
  Windows, macOS and iOS: the command line node, the app and the mobile library. A double free, a
  write past the end of a buffer and most writes to freed memory now stop the program with a
  message instead of silently damaging its data. Android keeps the system's allocator.
- Uses Oriel 0.22.2.

### Fixed

- macOS: `--mount`, the app's **Mount** page and WebDAV failed with `SystemResources` since 0.8.2.
- The device list no longer goes back to an older state when a slow reply arrives after a newer
  one, and it is cleared when the node stops or restarts.

## 0.8.3 - 2026-12-14

Devices on 0.4.0 and later work together. You can now download a whole folder, with everything
inside it, from the swarm folder or from another device's share.

### Added

- **Download folder** in the app (desktop and Android), on a folder's row in the swarm folder and
  in a device's shared folders. It keeps the folder's tree, shows files and bytes as they arrive,
  and keeps going when one file fails; the finished download says how many failed and why. Select
  several rows in the swarm folder to download them together. Up to four folder downloads run at once.
- `nomadfs swarm get <folder> --to <dest>` downloads a swarm folder from the command line. Ctrl-C
  stops it.
- The mobile library can download folders: `nomadfs_get_swarm_folder` and `nomadfs_get_share_folder`
  with progress and cancel tokens (`nomadfs_cancel_new`, `nomadfs_cancel_set`,
  `nomadfs_cancel_folders`), in the C header and the Java and Swift bindings, with new status codes
  for canceled, existing destination, too large, no space, permission denied and invalid data.

### Safety

- Every name in a folder is checked before anything is written. Names this system can't hold, such
  as `aux` or `a:b` on Windows, are skipped and listed. Folders are capped at 100,000 files,
  100,000 folders and 64 levels.
- A canceled or failed folder download removes only the folder it created. If that folder was moved
  or replaced meanwhile, it is left alone and the app or the command line says so. Deleting a
  downloaded folder from the Downloads view also refuses a folder that was replaced.

## 0.8.2 - 2026-11-25

Devices on 0.4.0 and later work together. Other programs on your computer can now reach your files
over WebDAV at a stable address, behind a login.

### Added

- An optional fixed WebDAV login. Set it on the Mount page or with `nomadfs webdav-login set <user>`
  (the password is read from stdin) and remove it with `nomadfs webdav-login clear`. The password
  is stored as a salted Argon2id hash, never as plain text. With a login, the address stays the
  same across restarts (`http://127.0.0.1:<port>/Swarm/`) instead of using a random token, and a
  configured `[webdav] port` starts the server with the node.
- The Mount page starts, stops and restarts the WebDAV server. When it can't start, for example
  because the port is already in use, the page says why and keeps the message until the next try.
- Programs running as another user on the same computer, such as a container or a service, can
  connect once you tick "Let other programs on this computer connect" (`allow_other_users = true`
  in `[webdav]`). It works only with a login set; otherwise only your own user gets in, as before.

## 0.8.1 - 2026-11-24

Devices on 0.4.0 and later work together. Nodes that share big folders use much less memory.

### Fixed

- A device sharing big folders no longer spikes its memory every 30 seconds. Rescanning a shared
  folder used to rebuild the index of every chunk in it; now it updates only the files that
  changed, and keeps each chunk's location once. On a node sharing 1.3 TB, memory went from about
  780 MB, peaking at 1.3 GB every 30 seconds, to a steady 500 MB.
- Freeing deleted space no longer walks every chunk of shared folders, which held 270 MB on a node
  sharing 1.3 TB and looked each chunk up twice on disk.

## 0.8.0 - 2026-11-21

Devices on 0.4.0 and later work together. Deleted files now free their space: update every device,
since each one frees the blocks it keeps only once it runs 0.8.0.

### Added

- Delete many at once: select files and folders in the swarm folder, or photos and whole days in
  Photos, and delete them in one go. A long press selects on phones, and right-click on desktops.
- Deleted files free their space: a few minutes after a delete (time enough to undo it), every
  device deletes the blocks no live file needs.
- Add files takes several at once, Add folder (desktops) adds a folder with everything in it, and
  files and folders dropped on the swarm folder are added where it is open, with progress and
  Cancel. Each file keeps its own date.
- Settings has an Offsite backup card: add a Cloudflare R2, AWS S3, Glacier Deep Archive or other
  S3-compatible bucket, back up now, check the backup and confirm the recovery words. The command
  line has `nomadfs backup add` and `nomadfs backup remove`.
- While the node starts, Photos and the swarm folder show placeholders instead of "NomadFS isn't
  running".

### Fixed

- Freeing space never deletes a file still being written, a file in a shared folder being
  rescanned, or the rest of a file whose tree has a damaged block (the collection stops and logs
  it). A device that lost its swarm folder list frees space again only after a sync brings its
  files back.
- New folder refuses a name a file already has.
- Uploads wait while the swarm folder syncs, and stop once, saying so, if the node restarts in the
  middle.
- Android: no system backup. It failed on the store's size, then killed the app, and would have
  copied the device key off the phone.
- Android: a RAW photo's preview no longer overflows the WebView's thread.
- Photos: a long press selects the photo pressed, on WebViews that cancel the touch or open their
  menu first.
- The offsite backup card no longer shows on every screen.
- The uploader no longer prints new recovery words to the node's log.

## 0.7.1 - 2026-11-17

Devices on 0.4.0 and later work together. Update every Windows computer: the app failed there from
its second start, and connecting to other devices could fail or crash.

### Fixed

- Windows: the app no longer shows "AccessDenied" on every page from its second start. Making the
  config file private needed it opened for writing; Windows keeps it private through your user
  profile, so the step is skipped there.
- Windows: connecting to other devices and accepting invites. The network was never initialised
  before setting connection timeouts, and that failure aborted every handshake.
- Windows: accepting an invite, unmounting or quitting can no longer crash the app: a listener was
  closed while it could still be accepting a connection.
- Windows: sharing a folder can no longer crash the app on a slow read.
- A failed save of the trusted devices keeps the previous list instead of deleting it, so paired
  devices aren't lost.
- Two parts of the app creating the device key at the same moment can no longer replace one
  another's key.

## 0.7.0 - 2026-11-16

Devices on 0.4.0 and later work together. Update first the device that copies many files through
the mounted swarm folder (a backup server): this release fixes files lost during large copies.

### Added

- A Photos page in the app: every photo and video in the swarm folder on one timeline, by the
  day it was taken, with thumbnails made and kept by the device that holds the file (RAW photos
  too) and a viewer that zooms. `nomadfs swarm photos` and `nomadfs swarm thumb` do the same from
  the command line.
- Offsite backup of the swarm folder to any S3-compatible bucket (Cloudflare R2, AWS S3,
  Backblaze B2, MinIO and others), set up in a `[backup.<name>]` section with its keys in a
  separate private file. Everything is encrypted on the device before it is uploaded; a backup
  opens with any of your devices or with 24 recovery words when every device is gone. It keeps a
  snapshot a day for 30 days and one a month forever, never drops a file because it was deleted
  in the swarm folder, and lists and restores every version it holds:
  `nomadfs backup <name> status|run|verify|restore|history|recovery-key|forget`. Restores can be
  interrupted and resumed. The offsite backup is new: try it with a test bucket first. Setting it
  up from the app comes in a later release.
- Deep archive: a target with `storage_class = "DEEP_ARCHIVE"` (or `GLACIER`) keeps its data in
  AWS's coldest storage, about $1 per TB a month. Restores from it take two steps: the first asks
  AWS to thaw the data (12 to 48 hours), running it again finishes. Data younger than the class's
  minimum storage time is never deleted early.
- Deep backup: a device set as the deep backup (`deep_backup = true`, or the switch in the app's
  settings) sends everything it keeps as swarm backup to the archive. It turns on swarm backup
  too, and the other devices show which device it is.
- Buckets with versioning turned on are refused: they would keep data you deleted from the backup.

### Fixed

- Files copied into the mounted swarm folder are no longer lost. A file was saved only after
  `close()` had already reported success, and a failed save was only logged: a large copy (a
  120 GB photo import) used up the open-file limit, 340 copies failed and about 50 files that had
  been reported written were gone. Now `close()` and `fsync()` save the file and return the error
  when the save fails, and an open file can't be cut off by a sync.

### Changed

- Uses Oriel 0.20.16.

## 0.6.5 - 2026-11-09

Devices on 0.4.0 and later work together. Nothing changes in how devices talk to each other;
update when convenient.

### Fixed

- Linux: the window the tray icon opens comes to the front on GNOME and KDE instead of staying
  behind other windows.

### Changed

- Uses Oriel 0.20.15. Release builds are checked to carry none of its development-only control
  code, and the Windows app's update download is now that checked executable, the same one the
  installer carries.

## 0.6.4 - 2026-11-09

Devices on 0.4.0 and later work together. Update the desktop app, above all on computers with an
NVIDIA graphics card.

### Fixed

- Desktop app with an NVIDIA graphics card: opening a video no longer freezes the window. The
  page and the player stopped drawing while the app kept running, so closing the viewer or moving
  to the next file seemed to do nothing. The app now draws with GTK's cairo renderer there (set
  `GSK_RENDERER` to choose another).
- The desktop app no longer crashes a few seconds after starting once a device is reached through
  a relay: the thread that checks a relayed connection had too small a stack for the libraries
  the app loads.
- The app's config folder is now made private to your user, as its config file already was: the
  step that tightened an old folder's permissions silently did nothing.
- Moving quickly between files, folders and their details can no longer show an older one over
  the one you opened last.
- Downloading the same file twice gives one download, and only a running download shows a
  progress bar.
- PDF previews open in a sandboxed frame, and questions asked one after another wait their turn
  instead of replacing each other.

## 0.6.3 - 2026-11-09

Devices on 0.4.0 and later work together. Update the devices that open files from others (phones
above all) and the swarm backup.

### Fixed

- Downloading or sharing a whole file from the phone now asks the connected devices and the swarm
  backup first, before searching the network for other copies, and it falls back to that search
  only if they can't serve the file. A file whose pieces are spread over many devices is no longer
  cut short at eight of them: up to 32 devices are asked for each piece, each at most once.
- When one transfer on a connection times out, the connection is kept: the other transfers on it
  carry on instead of failing with it.
- Closing streams and checking a relayed connection no longer wait on a slow link, so one stalled
  device can't hold up the upkeep of the others.
- A read that timed out now says the devices that keep the file can't be reached right now,
  instead of reporting an internal error.
- Removing a device from the swarm closes every connection it has, wherever it came from.

## 0.6.2 - 2026-11-09

Devices on 0.4.0 and later work together. Update the devices that open files from others (phones
above all) and the swarm backup.

### Fixed

- A phone could fail to open backed-up files with "This file's data isn't on any device you can
  reach" while the swarm backup had them and was connected. A read now always asks the connected
  backup before failing: also after another device said "not found", after an offline device
  failed, and after the backup itself said "not found" a moment earlier (it may have copied the
  file since).
- Files added by a device that later re-joined the swarm no longer start every read by trying
  that device's old identity, which no longer exists: reads of those files go straight to the
  backup.
- A connection through a relay that went silent is now noticed and replaced, as direct ones
  were. It no longer stalls reads for 10 seconds per block, and it can't hold up the upkeep of
  other connections.
- A block that arrives intact but can't be kept in the read cache (a full disk, say) is still
  shown.
- When a read fails, the message says why: none of the devices asked has it, the devices that
  keep it can't be reached right now, or they said no a moment ago (try again in a minute).
  Each failed read logs which devices were asked and what each answered, and the swarm backup
  logs the blocks it was asked for and doesn't have.

## 0.6.1 - 2026-11-08

Devices on 0.4.0 and later work together. The fix is on the reading side: update the devices
that open files from others, above all phones on mobile data.

### Fixed

- A phone on mobile data, reaching the swarm backup only through a relay, failed to open
  backed-up files at once with "NoHolder", though the backup had them. After a few failed
  attempts every device that could hold the file was waiting out its retry delay, so the read
  asked nobody. Now a read always asks someone: the devices still waiting are tried in order
  (the author, then the backups), and a device with a live connection, through a relay
  included, is asked whatever its retry delay says. Coming back in touch with the relay
  clears the delays.
- The backup device could be left out of the devices a swarm file is read from: only eight are
  asked, and one reached only through a relay (in no routing table) or not heard from since the
  app started could fall behind devices long gone. Connected devices now come first.
- A device that can't be found is looked up on the network once per retry delay, not on every
  read.
- Reads that fail now say why: "the devices that keep it can't be reached right now" or "no
  device is known to keep it yet", in the app, the mobile API, WebDAV and the local swarm API.

## 0.6.0 - 2026-11-03

Devices on 0.4.0 and later work together. Only a device that runs a program using the swarm
folder through the new local API (like Locket) needs 0.6.0.

### Added

- **The swarm folder without a mount.** The running node (the app or a service) serves the swarm
  folder to programs on the same device over a small HTTP API on `127.0.0.1`, behind a random token
  it writes to `<device folder>/api.json` (readable by you only, removed on exit). Only your own
  user's programs can connect: on Linux and macOS, every connection is checked to come from a process
  of yours. Files carry their content id as an ETag, so writes and removals can be conditional
  (`If-Match`, `If-None-Match: *`) and never overwrite an edit made meanwhile.
  [Locket](https://github.com/highercomve/locket) uses it to share a secrets vault between devices.
- **`nomadfs swarm`**, its command-line client: `status`, `ls`, `get`, `put` (with `--if-match`
  or `--create`) and `rm`.

## 0.5.2 - 2026-11-02

Devices on 0.4.0 and later work together. Only swarm backup devices need 0.5.2 for the fix below.

### Fixed

- A photo deleted on the phone before any backup device copied it stayed in the swarm folder for
  good: it failed to open on every device ("BlockNotFound") and the backup device retried it every
  minute. A backup device now removes such an entry, and the removal reaches every device, once the
  phone and every other device it can reach have said for 10 minutes that they don't have the data.
  A photo a backup device already copied always stays ("backup, not mirror"), a device that can't be
  reached doesn't hold the cleanup back, and a phone that can't be reached never loses anything.
- Opening a file whose data isn't on any device you can reach says so, instead of "Error:
  BlockNotFound".

## 0.5.1 - 2026-11-02

A fix for 0.5.0. Devices on 0.4.0, 0.5.0 and 0.5.1 work together.

### Fixed

- A device that isn't paired with any other device yet (the first one, or a fresh install) couldn't
  add, save or move anything in the swarm folder for its first minute in 0.5.0; it got an error. Only a
  device whose swarm folder state was lost, and that has other devices to pull it from, waits for them.

## 0.5.0 - 2026-11-02

Notes, rebuilt: Markdown notes that follow you across devices. Devices on 0.4.0 and 0.5.0 work
together; update them all to see notes the same way everywhere.

### Added

- **Notes.** Notes are Markdown files in the swarm folder's `Notes` folder: a note's title is its
  file name, and notebooks are folders. The Notes screen has a list with search (titles and text),
  pinned and notebook filters, and an editor that saves as you type, with a preview, rename, pin,
  move to a notebook, and delete with undo. Pins belong to each device.
- **Conflicts you can settle.** When another device changed a note you are editing, a banner offers
  to keep both, use theirs, or replace it with yours; conflict copies are grouped under their note,
  with a view to merge them.
- **Sharing.** Share a note to another app, copy its text or export it; share text from another
  app into a new note (Android), and open a note from a `nomadfs://note/` link (Copy link).
- Notes from earlier versions are renamed after their title (`.md`) the first time.

### Changed

- The list updates when another device changes a note, instead of on a timer.
- Back on phones closes an open menu before it leaves the screen.

### Fixed

- A device's own edits made one after another while it was away no longer turn into conflict copies.
- A device that lost its swarm folder's state waits for a peer before it edits, so its new edits
  can't be dropped as older than its own earlier ones.

## 0.4.0 - 2026-11-01

A clean break in the handshake: **every device needs 0.4.0**. Devices on 0.3.x and 0.4.0 can't
connect to each other, so update them all; nothing needs pairing again. The apps and
`nomadfs --upgrade` update themselves as before.

### Security

- A device answered anyone who connected to its port with its keys: its transport key, its device
  identity and its node ID, before checking the swarm key. The swarm key is now checked first
  (`Noise_XXpsk0`), and a device without it gets nothing back.

### Fixed

- The Learn pages said encrypted frames carry at most 1024 bytes; they carry up to 64 KiB.

## 0.3.18 - 2026-11-01

Steadier connections on weak and changing networks. Devices on 0.3.17 and 0.3.18 work together.

### Fixed

- On a weak mobile signal, a large piece of a file could take longer to arrive than the
  keepalive's 45 seconds, and the connection was closed in the middle of it, again and again.
  Every byte received now counts as an answer.
- A connection whose path died with data still waiting to be sent could hold up the checks of
  every other connection for many minutes. A write now gives up after 15 seconds.
- With no relay answering, a device kept retrying every 5 seconds for as long as it lasted, which
  costs battery on a phone. It retries every 5 seconds for 2 minutes, then every 15, then every 30,
  and with no network at all it waits the usual 30 seconds.
- Revoked devices were still dialed again from the list of devices a device remembers. They are
  forgotten now.

## 0.3.17 - 2026-10-31

Connections that survive the real world: away from home, devices stay listed and come back in
seconds after a network change. Devices on 0.3.16 and 0.3.17 work together.

### Fixed

- A connection that died without a word (a mobile network dropping it, a phone switching to Wi-Fi)
  stayed "open" for good: devices behind it vanished until the app was restarted. Idle connections
  now send a keepalive every 15 seconds, and one that hears nothing for 45 seconds is closed and
  dialed again.
- Devices reached through a relay disappeared every few minutes: their relayed connection was
  closed as idle. They are remembered and checked like any other device now.
- After losing its relay (the public node, or the device on both networks), a device waited up to
  several minutes before trying again. It retries every 10 seconds, every 5 while cut off, and
  every other device at once when the relay is back: about 30 seconds from the network coming back
  to every device listed.

### Changed

- A device that misses one answer stays listed for 45 seconds, so a network switch or a relay
  being set up again doesn't empty the list.
- Each refresh of the device list asks every listed device again, which also sets its relay up
  again.

## 0.3.16 - 2026-10-31

Away from home, your devices show up again. Devices on 0.3.15 and 0.3.16 work together.

### Fixed

- Away from home, devices reached through a relay (a device on both networks, or a NomadFS node on
  a cloud server) weren't listed, and their shares couldn't be browsed or their files opened: only
  devices with a direct route appeared. The swarm folder didn't sync with them either. They are
  listed and reachable through the relay now, as soon as it carries the connection.

## 0.3.15 - 2026-10-31

Install from a terminal on every desktop, and crash reports with names from Google Play. Devices
on 0.3.14 and 0.3.15 work together.

### Added

- Install scripts for macOS and Windows. On Linux and macOS,
  `curl -fsSL https://raw.githubusercontent.com/highercomve/nomadfs/main/scripts/install.sh | bash`
  installs the app and the command line (macOS: the app in `/Applications`, Apple silicon); on
  Windows, `irm https://raw.githubusercontent.com/highercomve/nomadfs/main/scripts/install.ps1 | iex`
  runs the installer silently and puts `nomadfs.exe` on your PATH. Every file is checked against
  the release's checksums.
- The website has a download section with every platform's files, Google Play (for invited
  testers) and the APK.

### Changed

- The Google Play build carries the app's native debug symbols, so crash reports in the Play
  Console show function names. The app itself is the same size.

## 0.3.14 - 2026-10-31

The folder mount comes to macOS and Windows: every reachable device's shares and the swarm folder,
in Finder and Explorer like any other disk, with the swarm folder writable. Devices on 0.3.13 and
0.3.14 work together.

### Added

- **macOS and Windows: the mount.** The app's **Mount** tab and `nomadfs --mount` show what the
  Linux mount shows: `<device>/<share>/…` read-only and `Swarm/…` read and write (copy, rename,
  delete, new folders). macOS mounts a folder (`~/NomadFS` by default) with its own WebDAV client;
  Windows maps a drive letter (the first free one by default) through its WebClient service. **Open
  folder** opens it in Finder or Explorer.
- `nomadfs --webdav <port>` serves the same over WebDAV on this computer without mounting it (`0`
  picks a free port) and prints the address to connect to; `NOMADFS_WEBDAV_LOG=1` logs each
  request.

### Security

- The WebDAV server listens on 127.0.0.1 only, under an address with a random token that is new
  each time it starts, and refuses requests naming any other host (so a web page can't reach it
  through DNS rebinding). On Linux and macOS it also serves only your own user's programs: another
  account on the same computer is refused even when it knows the address (macOS shows every
  mount's address to every account).

### Changed

- The swarm folder refuses a file over a folder of the same name, which would have hidden what the
  folder held.
- The desktop app on macOS unmounts before it exits when it is told to stop (logout, `kill`), so no
  dead volume stays behind.

### Fixed

- Windows: network timeouts were ignored, so a stalled connection could wait forever.

### Known limits

- Windows: the WebClient service must be running (Windows 10 and 11 start it when needed). It
  refuses files over 50 MB by default; [Shared folders & mount](https://nomadfs.foreachdeveloper.com/docs/shared-folders/#mount) shows how to
  raise that.

## 0.3.13 - 2026-10-31

The Windows and macOS apps update themselves, like the AppImage. Devices on 0.3.12 and 0.3.13
work together.

### Added

- Windows and macOS: the app checks for new releases and installs them when you choose, then
  restarts. Updates are signed; the app checks the signature and the download before it replaces
  itself. Coming from 0.3.12, install 0.3.13 by hand once (0.3.12 only links the release).
- The macOS command line updates itself too (`nomadfs --upgrade`), like Linux and Windows.

### Fixed

- macOS: local network discovery joined its multicast group with Linux's option numbers, and
  failed.

### Changed

- Uses Oriel 0.20.7 (its Windows installer no longer waits on a message box when installed
  silently, `setup.exe /S`).

## 0.3.12 - 2026-10-30

NomadFS runs on Windows and macOS: the desktop app and the command line. Devices on 0.3.11 and
0.3.12 work together.

### Added

- **Windows**: an installer for the desktop app (`nomadfs-gui-0.3.12-windows-x86_64-setup.exe`) and
  the command line (`nomadfs-0.3.12-x86_64-windows.exe`, which `nomadfs --upgrade` keeps up to date).
- **macOS** (Apple silicon): the desktop app (`nomadfs-gui-0.3.12-macos-arm64.dmg`), signed with
  NomadFS's own certificate so macOS keeps its permissions across updates, and the command line.
  Both are built and tested on a Mac by the release workflow.
- The Windows and macOS apps aren't signed by Microsoft or Apple yet: the first launch asks
  (Getting started explains what to click).

### Fixed

- Windows and macOS devices announce their own addresses (local network, Tailscale and other
  VPNs): invites and pings carried none, so other devices could only reach them by the address
  they happened to see.
- macOS: the node couldn't find the home folder (it read Linux's `/proc`); local network discovery
  used Linux's socket option numbers.
- Windows: the node crashed when it stopped (the listening socket closed under a waiting accept);
  the app staged files in a `/tmp` that doesn't exist there.

### Changed

- `nomadfs --upgrade` says so plainly when the latest release has no command line for this
  platform.

## 0.3.11 - 2026-10-30

Videos play in the desktop app's viewer on NVIDIA graphics, sized to the viewer. Devices on 0.3.10
and 0.3.11 work together.

### Fixed

- Desktop (Linux) with NVIDIA graphics: playing a video crashed the app (GTK's Vulkan renderer
  failed in the driver). The app now draws with GTK's GL renderer there.
- Desktop: a video playing in the viewer grew to its own size and spilled past the viewer; it now
  fits the space under the viewer's bar.

### Changed

- Uses Oriel 0.20.6.

## 0.3.10 - 2026-10-30

The file viewer plays videos in place, under its own bar, with a fullscreen button, and has every
action the file lists have. Devices on 0.3.9 and 0.3.10 work together.

### Added

- **Videos play inside the viewer.** The native player sits under the viewer's bar, so the file's
  name, previous and next, and its menu stay at hand. Its fullscreen button covers the screen (on a
  phone, a landscape video turns sideways); Back, Esc or the button come back.
- **The viewer's ⋮ menu** has what right-clicking the file in its list offers: open in another app,
  download, details, the links, and for the swarm folder rename, move and delete (those close the
  viewer). For a download: open in another app, show in folder, copy the path, remove, delete.

### Fixed

- Downloading from the viewer gave no feedback: the "Downloading…" notice was hidden behind it. It
  now shows over the viewer's bar, and tapping it opens Downloads.
- A menu or dialog opened over a playing video was hidden behind the player; the player now steps
  aside while one shows.

### Changed

- Uses Oriel 0.20.5 (the embedded video player).

## 0.3.9 - 2026-10-30

The command line updates itself: `nomadfs --upgrade`. Devices on 0.3.8 and 0.3.9 work together.

### Added

- `nomadfs --upgrade` replaces the command line binary with the latest release's, after checking
  the release's signature and the download's checksum. It asks first (`--yes` doesn't); `--check`
  only says whether there is a newer one. A running node uses the new binary once restarted.
  Releases now carry `latest-cli.json`, a signed manifest for the command line binaries, so the
  first upgrade available is to the release after this one.
- `nomadfs --version` (`-V`).

### Fixed

- Swarm folder: in a window around 1000 px wide, the type filters were squeezed between the search
  and the buttons and cut off. The search and the buttons share a line, and the filters get the
  next one.

### Changed

- Uses Oriel 0.20.4 (its `oriel_updater` module, for `--upgrade`).

## 0.3.8 - 2026-10-30

Downloaded files open in other apps, and their folder opens, on Android and ChromeOS too. Devices
on 0.3.7 and 0.3.8 work together.

### Fixed

- **Open folder** in Downloads failed on Android (the page's link to the folder was refused). The
  folder now opens in Files, or in Downloads where Files can't show it.
- **Open in another app** on a downloaded file handed other apps a `127.0.0.1` link, which ChromeOS's
  own apps (Chrome, Gallery) can't reach from outside the Android container. The file itself is
  now shared with the app picked, read-only, so Photos, Gallery or any other app opens it.
- On a Chromebook, streaming a file that isn't downloaded offers only Android apps, which can reach
  the link.

### Changed

- Uses Oriel 0.20.3 (`App.openPath`).

## 0.3.7 - 2026-10-30

Adds a Downloads view: see where each download was saved, follow its progress, and play it or
open it from there. Devices on 0.3.6 and 0.3.7 work together.

### Added

- **Downloads** in the navigation bar (phones) and the sidebar (desktop). Downloads run in the
  background with a live progress bar and a Cancel button; the tab shows how many are running.
- Finished downloads play and preview from the saved file, open in another app, or show their
  folder (the Files app on Android, the file manager on the desktop). The right-click (long-press)
  menu also copies the path, removes the entry from the list, or deletes the file.
- Failed and canceled downloads say why and can be downloaded again.
- The list is kept across restarts; a download cut off when the app stopped is marked interrupted
  and its partial file deleted.

### Changed

- Starting a download no longer waits for it to finish: a notice says it started and another when it
  is done, and both open Downloads.
- Closing the node cancels downloads in progress instead of waiting for them.

## 0.3.6 - 2026-10-30

Adds separate copyable links for this device, the local network, and Tailscale.
The network link listener starts only when requested. Devices on 0.3.5 and 0.3.6 work together.

### Added

- File actions can copy a link addressed to the LAN IP or the device's Tailscale IP, as well as
  the existing device-local link. The URL streams through the same capability-protected media
  endpoint; it works while NomadFS is running on the device that created it.

## 0.3.5 - 2026-10-30

A maintenance release: no change in how NomadFS behaves. Devices on 0.3.4 and 0.3.5 work
together.

### Changed

- The app's device list and mount start only shape what the core answers: the core formats
  device fingerprints and waits for a mount to appear.

### For developers

- Discovery's membership news and relaying no longer import the DHT node: they are
  `Gossip(Node)` and `Relay(Node)`, so the files depend on each other one way.
- The last repeated code went: one `~` expansion (`env.expandHome`), one peer sample for the
  gossip sweeps, one test store helper. `zig build atlas`: 0 errors, 2 warnings.

## 0.3.4 - 2026-10-30

Folder backups now go into the swarm folder, and this release takes in a full code review:
two data-loss bugs, a crash and a long list of reliability fixes. Devices on 0.3.3 and 0.3.4
work together; update them all for the relay and sync fixes.

### Changed

- **Backed-up folders are in the swarm folder.** A folder a device marks for backup (a phone's
  Camera) appears there as `<device>/<folder>/`, each file with its own date, and every backup
  device keeps it like any swarm file: stored once, nothing copied on the phone. It's a backup,
  not a mirror: freeing space on the phone keeps the photos in the swarm; a photo deleted or
  moved in the swarm folder isn't added back. The separate "(backup)" folders are gone; a backup
  device moves the ones it kept into the swarm folder (deleted files included) on its first start.
- **Files keep their original dates.** Adding a file keeps its modified time, and times set
  through the mount (`touch`, `cp -p`, `rsync -t`/`-a`) are stored and reach every device, so
  sorting by date follows the photos, not the order they were copied.
- **Tickets and invites list every address** (LAN and VPNs such as Tailscale) from the app and
  the command line, so pairing works away from home too.
- **A quiet swarm sends nothing for the swarm folder**: devices announce their folder's digest
  in the pings they already exchange and fetch a manifest only when it differs.

### Added

- `nomadfs --join <code>` joins a swarm from the command line, the same way the app does.
- The swarm folder shows when a device's changes couldn't be synced ("N couldn't sync").

### Fixed

- **Renaming a folder onto a folder with files in it deleted its contents on every device.** It
  now fails with "directory not empty", as on any disk.
- **Devices reached only through a relay stayed unreachable from outside** (a home server whose
  link to the relay was itself relayed); the app away from home saw only the relay. Direct
  connections are preferred and retried.
- The app crashed when a mount failed.
- Swarm folders stopped syncing once their manifest passed 10 MiB (about 11k-37k files); the
  limit is now the manifest's own, 64 MiB.
- One slow or offline device no longer freezes the app: previews, downloads, browsing and the
  device list don't hold its lock while they wait, and the device list asks every device at once.
- A device that answers on no address isn't redialed by every caller (up to 2 minutes).
- Revoking a device from the command line while a node runs now closes its connections, as the
  app's revoke does; a revocation from another device also stops reads from going to it.
- Two nodes can no longer run on the same configuration (the app and `nomadfs --mount`, say);
  the second one says so instead of overwriting the first one's files.
- A rotated swarm key is adopted by nodes run from the command line too (they kept the old key),
  with or without `--config`.
- The mobile API saves the read cache limit; the File Details view finds a file a backup device
  holds; a swarm conflict copy always gets a valid name.
- Hardening against misbehaving peers: bounded walks of their file trees, per-message size limits
  before reading, a cap on peers asked per DHT lookup, downloads stopped at the listed size, and
  a deadline on router (UPnP) replies.
- Shutdown stops every background thread before freeing what it uses.

### For developers

- One core service per feature for the command line, the app and the mobile API (membership,
  settings, shares, backups, file reads, key rotation, joining); `zig build atlas` checks the
  layers (0 errors); `fs` reaches the network only through `cluster`; discovery's gossip and
  relaying are in their own files; shared transport and storage helpers replace their copies.

## 0.3.0 - 2026-10-29

A clean break: **every device needs 0.3.0**. The app has a new ID
(`com.foreachdeveloper.nomadfs`): on Android, uninstall the old NomadFS, install this one and
pair the phone again; on the desktop, install it from the release (installed 0.2.x apps won't
offer this update). Devices on 0.2.x can't sync the swarm folder with 0.3.0 devices.

### Added

- **Reads from every device that has the file, at once.** A new distribution layer picks, for
  each piece of a file, the device expected to answer first, by measured speed and current
  load: a stream draws from every holder, mostly the fastest, and keeps going when one is slow
  or goes away. A device that doesn't have the file is remembered, not asked for every piece.
- **Copies on more devices.** **Node & trust → Keep each swarm file on** (or `--copies N`): one
  signed setting for the whole swarm keeps each swarm folder file on N devices, chosen per file
  among those that accept copies; every device works out the same choice on its own. Phones
  don't accept copies unless **Accept copies of other devices' files** is on
  (`accept_copies` under `[storage]`). Backup devices still keep everything.
- **Backed-up folders open while their device is off**: a phone's photos come from the backup
  device.
- **Network numbers**: a device's About shows the bytes it sent and received;
  `nomadfs --bench-read` and `--bench-idle` measure reads and idle traffic.
- **How it works**, a new page in the docs, and a rewritten chapter of the learning book on the
  distribution layer.

### Changed

- **Far less background traffic.** The swarm folder's listing (850 KB for a few thousand files)
  was pulled from every device every 10 seconds; now only a short fingerprint is, and the
  listing travels when it differs. An idle device went from 7–17 MB a minute to tens of KB.
- Copies are pulled by the devices that keep them; nothing is pushed when a file is saved.
  `swarm_replicas`, `replicas` and the `PUT_BLOCK` message are gone: a device stores only
  blocks it asked for.
- Lists show placeholder rows while they load, and an answer for a folder you already left no
  longer replaces the one you're on.
- The swarm folder's breadcrumb, search and sorting match Browse.

## 0.2.5 - 2026-10-29

### Added

- **About a device:** the ⓘ next to a device (and in the header while browsing it) asks it about
  itself: NomadFS version, platform, uptime, free disk space and what NomadFS uses there (kept
  blocks, read cache, quota), connections, shared folders, the swarm folder and backups, with a
  health check that flags low disk space, folders it can't read, no connections, a swarm folder
  not synced lately, and backups on mobile data. A device answers only devices it's paired with.
- **The swarm folder searches and sorts like Browse:** a search field (`/` or Ctrl+F), sortable
  Name, Size, Modified and Added by columns on wide windows and a sort menu on phones, folders
  first, the order remembered.

### Changed

- The swarm folder's breadcrumb has its own row, like Browse's; on phones **New folder** and
  **Add file** sit in a row of their own above the search.

### Fixed

- Browse: the Size header lined up left of the sizes, and folder rows were offset from file rows.

## 0.2.4 - 2026-10-29

### Fixed

- Closing the app while **Shared folders** checked where a folder is backed up could crash it.
- Quitting, or stopping a backup device, no longer waits for a whole folder copy to finish.
- Adding a file to the swarm folder with `swarm_replicas` set no longer freezes the folder,
  syncing and the app while the file is pushed to other devices.
- **File details** no longer blocks the app while it reads a file's structure from another device.
- A device could stay in the swarm after being removed, when it was added from a device whose
  clock ran ahead. Membership dated more than 10 minutes ahead is refused.
- A backup device that can't read its list of backups moves it aside instead of overwriting it;
  that list is the only record of the photos kept after the phone deleted them.
- A backed-up folder that grows past what one folder can hold (65,535 entries) keeps working:
  the files deleted on the phone move into a `Deleted before <date>` folder.
- A folder copied again only reads its index from disk, not every photo: a new photo in a
  large camera folder no longer re-reads the whole folder.
- Very deeply nested folders can't crash a backup device.
- Devices no longer resend the whole member list on every ping to a device that refused part of it.
- A device whose backup information fails still lists its shared folders.
- Two devices with the same name backing up a folder of the same name both show, told apart by
  device ID; long backup names keep whole characters and the "(backup)" ending.
- A phone sharing its mobile data as a hotspot no longer counts as being on Wi-Fi for backups.

## 0.2.3 - 2026-10-29

### Added

- **Swarm folder replication**: Configure `swarm_replicas = N` in `[storage]` or `--swarm-replicas N` to push new and edited files in the swarm folder to up to N online peers immediately upon save.
- **Settings**: Added a replica count selector for the swarm folder in the desktop and mobile settings panel.
- **Pairing with one device pairs the whole swarm.** Members vouch for each other, so a device
  paired with one member is trusted by all of them.
- **Folder backup**, like a phone's camera backup: mark a shared folder for backup (presets for
  Camera, Screenshots and WhatsApp) and every swarm backup device keeps a copy, on Wi-Fi only.
  Photos deleted on the phone stay in the backup, listed as `<device> · <folder> (backup)`.
  **Shared folders** shows where each folder is backed up.
- **File details:** the ⓘ next to a file shows its content ID, its chunks and the block tree above
  them, and a map of where this device holds each chunk.
- A shared folder that can't be read says why instead of "Scanning…" forever.

## 0.2.2 - 2026-10-29

### Fixed

- **About → Read cache** on a phone: the size has a line of its own and the controls sit below
  the text instead of squeezing it into a narrow column; the limit menu matches the app.

## 0.2.1 - 2026-10-28

### Fixed

- The one-time move of old blocks into the read cache waits for every share's first scan to
  finish, however long it takes, instead of giving up after 30 minutes. A large share still
  hashing could otherwise have had some of its own blocks moved into the cache.

## 0.2.0 - 2026-10-28

### Added

- **Read cache.** Files opened from other devices are kept in a read cache, so they open again
  without the network, and the least recently read blocks make room when it is full. It holds
  2 GB by default: `cache_mb` under `[storage]` (`0` = no limit), or the limit setting in the app.
  What a device writes, backs up or receives as a replica is kept apart and never evicted.
- **See and clear it:** **About → Read cache** in the app shows its size, with **Clear cache**;
  on the command line, `nomadfs --cache` and `nomadfs --clear-cache`.
- On first start, 0.2.0 moves the blocks it fetched before into the read cache, once, keeping
  the device's own shares and swarm folder files.

### Changed

- `quota_mb` now applies only to the blocks a device keeps; the read cache has its own limit.

## 0.1.1 - 2026-10-28

### Fixed

- **Android:** a fresh install couldn't start its node or join a swarm. The device identity
  was saved in a way Android doesn't allow apps, and a failed network accept crashed the app.
  The desktop app and the command line for ARM had the same accept bug.
- Invite and pairing codes typed on a phone are accepted when the keyboard capitalizes the
  first letter.

## 0.1.0 - 2026-10-28

A fresh start. This release breaks compatibility with every earlier build,
which were all withdrawn: **update every device and join them again**.

### Breaking

- **Handshake v2.** Connections use the standard `Noise_XXpsk3_25519_ChaChaPoly_BLAKE2s`,
  with the prologue and the ephemeral keys mixed in as the Noise spec requires, and
  checked against the published Cacophony test vector. Earlier builds can't connect.
- **New trust store (`NMDFSTR2`).** The first start of 0.1.0 moves an old trust store to
  `trust.store.v1.bak` and starts empty: pair or invite your devices again.
- **Signed revocation time.** Revocations sign when they were made (`nomadfs-revoke-v2`),
  so re-pairing a removed device is no longer undone by an older revocation.
- **UPnP is off by default**, for the command line too (`upnp_enabled = true` turns it on).
- **On Android**, uninstall the earlier app before installing 0.1.0: its version number is
  lower, so Android won't install it over the old one.

### Added

- **Notes in the swarm folder.** Text drop stores each note as a `.txt` file in the swarm's
  `Notes` folder, so every device lists every note; earlier notes move there on their own.
- **Storage quota.** `quota_mb` under `[storage]` caps the space blocks from other devices
  can take (0, the default, is unlimited).
- **Device names you can trust.** Paired devices are named after their pairing label in the
  app and the mount; unpaired devices always show a device-ID suffix and a "Not paired" badge,
  so another device can't pass itself off by copying a nickname.

### Security

- Invites: the joining device must prove it holds the identity in its ticket, the inviter
  checks expiry itself, and an older ticket can't replace a newer one.
- Revoked devices are refused under every policy, and their open connections are closed.
- Limits on what unauthenticated and authenticated peers can make a device spend:
  handshakes in flight (with a total deadline), connections, request threads, memory per
  request, block sizes, and the DAG a read may walk.
- The DHT keeps only addresses learned first-hand and drops unusable ones (loopback from
  others, port 0, multicast, link-local).
- UPnP, when on, uses a one-hour lease renewed while running and removed on stop, and only
  trusts a router on the local network.
- The app writes its configuration atomically and private (`0600`, directory `0700`).

### Fixed

- Crashes: truncating a swarm folder file after closing it; a peer sending a huge file
  size or version clock; a second invite join (double free).
- Shutdown: no use of freed memory while requests finish, no hang while discovery dials.
- The mount serves several requests at once, so one slow device no longer freezes it, and
  frees what the kernel forgets; long sessions no longer grow without bound.
- A swarm folder too large to load is moved aside instead of overwritten, and deletions are
  forgotten after 90 days. A device offline for longer may bring a deleted file back.
- Many smaller leaks and races in the trust store, the mobile library, the app and the
  storage engine.
