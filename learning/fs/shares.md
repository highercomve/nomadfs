# Chapter 5.1: Shared Folders and the Filestore

A **share** is a folder on one device, published under a name. The device keeps its files where
they are; the rest of the swarm sees the share's listing and fetches file contents on request, one
block at a time. Concepts: [Merkle DAG](https://nomadfs.foreachdeveloper.com/learn/merkle-dag/).
Usage: [Shared folders & mount](https://nomadfs.foreachdeveloper.com/docs/shared-folders/).

## 1. `ShareIndex` (`src/fs/shares.zig`)

```zig
pub const Share = struct {
    name: []const u8,
    path: []const u8,
    root: ?codec.Cid = null, // null until the first scan has something to list
    indexing: bool = false,   // the first scan is still running: `root` is partial
    size: u64 = 0,
    files: u64 = 0,
    scanned_at: u64 = 0,
};
```

- `add(name, path)` registers and scans at once (the app's **Share** button);
  `register(name, path)` only records the share, which the rescan thread scans right away (start-up
  uses this so a large folder never delays the node).
- `remove(name)` drops a share and its filestore table.
- A background thread (`start`/`stop`) calls `rescanAll` every `rescan_interval_ns` = **30 s**.
- `listing()` encodes the current shares as a **dir block** (tag `0x02`, see
  [DAGs](../storage/dag.md)): one entry per scanned share, `kind = .dir`, `cid` = the share's
  root, `size` = total bytes, `mtime` = `scanned_at`. Shares are scanned one at a time; one whose
  first scan hasn't started is listed as an empty dir with `mtime` 0 (as "Indexing…" in the app),
  and from its first progress report on with what it has (below).

### The first scan lists as it goes

A large folder (a media disk) takes hours to hash the first time. Rather than hide it until then,
the first scan of a share reports progress (`scan.Progress`): after `progress_first_ns` = **1 s**
and then every `progress_interval_ns` = **10 s**, the scanner builds a root from what it has done so
far (the directories still being scanned, each holding what it has, stored as dir blocks) and the
share lists that root with `indexing = true`. Other devices see the share fill in.

A folder's whole listing is read before any of it is scanned, its own files are hashed before its
subfolders, and a report lists the subfolders not reached yet as **empty dirs with mtime 0** (real
folders carry their modification time). So every top-level folder of a large disk shows up at once,
and the app shows the unreached ones as "Indexing…".

Every partial root has to be readable, so each report also hands the files scanned since the last
one to the filestore as a **segment** of their own (`Filestore.append`) and the scanner starts a new
table. The scanner never writes to a table a reader can see. Later rescans build one whole table and
`replace` all the segments.

### `GET_SHARES`

`Node.handleGetShares` (`src/net/discovery/node.zig`) replies with `SHARES { nickname, listing }`:
the device's nickname and that dir block (an empty dir block when nothing is shared). Because the
listing is an ordinary dir block, the receiver decodes and validates it with the same code as any
directory (`tree.decodeListing`).

## 2. Scanning (`src/fs/scan.zig`)

`Scanner.scan(path)` returns `Result { root, size, files }`:

- Every **regular file** becomes a file DAG built by `DagBuilder` with the FastCDC chunker
  ([blocks and chunking](../storage/block.md)).
- Every **directory** becomes a dir block (`codec.encodeDir`) listing its children by name.
- **Skipped, not fatal:** symlinks (directories are opened with `follow_symlinks = false`), devices,
  sockets and other special files; names that fail `codec.isValidName` (empty, `.`/`..`, containing
  `/`, `\` or NUL, longer than 255 bytes); entries that can't be read (logged as
  `share: skipping …`); and subtrees deeper than `max_depth` = **32**.
- **Reuse:** the index keeps, per file, a hash of what the file system says of it (size, mtime,
  ctime, inode), its CID and where its leaves sit. A file whose hash matches the previous scan is not
  read again. Files no longer found under a share are forgotten at the end of its scan.
- **One set of buffers:** the chunker's buffer and the leaf buffer (`DagBuilder.Scratch`, 1 MiB
  each) are allocated once per `Scanner` and reused for every file. Allocating them per file made
  small files cost about 1 ms each (15 ms on a Rockchip RK3399), 70 times the hashing itself.

### The scan cache (`src/fs/scan_cache.zig`)

What the scanner remembers is also kept on disk, in one `scan-cache-<16 hex digits>` file per shared
folder in the store directory, so a restart doesn't re-read every shared file. It is an append-only
log after a header:

```
folder: [u8 3][u16 len][path below the shared folder][sum]   the records after it are of files in there
put:    [u8 1][u8 len][name][u64 stat hash][u32 whole][cid: 32][sum]
drop:   [u8 2][u8 len][name][sum]
```

`whole` is the file's length if it is one chunk, else 0; `sum` is a checksum of the record and of the
folder it is in. The last record for a file wins; a torn record at the end (a crash mid-write) is
ignored and overwritten, and a file whose record has a wrong checksum is hashed again; the log is
rewritten without stale records once they outnumber the live ones. Up to 0.8.4 all folders shared one
`scan-cache` file: the first scan of each folder takes over what it says, and it is deleted once every
share has its own.

Leaves are not recorded: a file's parent blocks are already in the store and list them. When a
cached file is needed, `Scanner.keepParents` walks them with `StorageEngine.getLocal` (the
store's own block files only, never a shared file). A balanced DAG keeps every leaf at one depth,
so the first child of a parent tells whether its links are leaves (not stored) or more parents. A
file with one leaf has no parent: its root is that leaf.

An unchanged rescan reproduces the same root CID; any change below the folder changes it.

## 3. The filestore (`src/fs/filestore.zig`)

Copying every shared file into the block store would double the disk space used. Instead the scan
runs `DagBuilder` with a **`leaf_sink`**: leaves are hashed but not stored, and the sink records
where each leaf's bytes sit.

```zig
pub const Leaf = struct { cid: Cid, offset: u64, len: u32 };
```

Only parent and dir blocks are written to the store. What the scan learns goes into the share's
`FileIndex` (`src/fs/file_index.zig`): folders, files and chunks as small fixed-size records in pages
that never move, each name kept once without its path, found through hash chains that grow a bucket
at a time. One scanner thread changes it, a short locked step at a time, so readers can look blocks up
during a scan. A path is only put together when a file is opened.

A file of one chunk is its own chunk record. The chunks of a bigger file sit eight to a group, 16 bytes
each (75 bits of the CID, the length, the next in the hash chain), so a chunk costs about 22 bytes in
all: its offset is the group's plus the lengths before it. 75 bits are enough to find a chunk, since
what is read is hashed and compared whole.

The filestore plugs into the engine through `StorageEngine.External { getFn, hasFn }`
(`src/storage/engine.zig`): when `get` finds no block file for a CID it asks the filestore, which
reads the bytes from the original file **and re-hashes them**. If the file changed since the scan,
the hash no longer matches and the block reads as missing, never as wrong data; the next rescan
records the new content. A chunk in several files is found in each ("any copy serves").

Peers fetch shared files with the same `GET_BLOCK` as anything else; they can't tell a filestore
block from a stored one.

## 4. Reading a tree (`src/fs/tree.zig`)

```zig
pub const Loader = struct {
    ctx: *anyopaque,
    loadFn: *const fn (ctx: *anyopaque, cid: *const Cid, allocator: std.mem.Allocator) anyerror![]u8,
};
```

A `Loader` returns verified bytes for a CID. `Loader.local(store)` reads the local store only.

- `listDir(allocator, loader, cid)`: loads one dir block, returns a sorted `Listing`
  (`find` is a binary search).
- `resolve(allocator, loader, root, "a/b/c")`: walks a path, one dir block per component.
- `readAt(allocator, loader, root, offset, dest)`: copies a byte range. For each leaf it descends
  from the root, skipping parent links by their subtree `size` until the link that contains the
  offset (`readLeafAt`, at most 64 levels). Only the blocks covering the range are loaded.

## 5. Reading another device's files (`src/fs/remote.zig`)

This module decides *what* to read and from *whom it may come*; the cluster layer decides *where
each block comes from* ([Chapter 4](../cluster/overview.md)).

- **`readShareAt(peer, root, offset, dest)`**, used by the mount, the app's viewer, downloads and
  file details: lists the share's likely holders (`holders.forOrigin`: the sharing device, then
  devices known to keep backups of its folders) and reads through the read-ahead, whose workers
  ask the fetcher per block. A phone's backed-up photos open from the backup device while the phone
  is off.
- **`Remote { block_manager, store, peer, root }`** and **`MultiRemote { peers, root }`**: tree
  loaders that hand each block to `Fetcher.fetch` with one or several holders. Fetched blocks are
  verified and kept in the read cache, so a file read once reads offline afterwards, until the least
  recently read blocks are evicted past `cache_mb` ([the read cache](../storage/engine.md#the-read-cache)).
- **`Remote.shares()`**: sends `GET_SHARES` (meaning, so it stays here), returns the nickname, the
  listing and the peer's authenticated device ID, and notes for the cluster layer which devices keep
  copies of whose folders (from the reply's `backup` field).
- **`knownPeers(block_manager, allocator)`**: every node ID in the routing table. This is the
  "devices I know" list used by the mount, the swarm sync and the backup.
- **Unreachable devices** back off in the fetcher, not here ([Chapter 4.1](../cluster/fetcher.md)):
  5 s, doubling up to 60 s; a successful block or `GET_SHARES` reply clears it. (A global
  `HealthGate` in this module did the same before the cluster layer was restored.)

```mermaid
sequenceDiagram
    participant R as Reader (app / mount, fs/)
    participant L as Fetcher (cluster/)
    participant S as Local store
    participant P as Best holder (owner or backup)
    R->>L: block cid of file root, holders
    L->>S: get(cid)
    alt held
        S-->>L: bytes (verified)
    else missing
        L->>P: GET_BLOCK cid
        P-->>L: bytes (from its filestore or store)
        L->>S: putCached(cid, bytes), SHA-256 checked
    end
    L-->>R: bytes
```

> Marked shares are kept by every swarm backup device ([Chapter 5.3](./backup.md)); there is no
> per-share choice of *which* backup device yet.
