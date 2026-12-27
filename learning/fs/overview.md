# Chapter 5: Folders (`src/fs/`)

The [storage stack](../storage/overview.md) stores content-addressed blocks and DAGs. The
network stack ([transport](../net/transport/overview.md) and [discovery](../net/discovery/overview.md)) moves
them between devices. `src/fs/` is what a person actually sees: **shared folders**, the **swarm
folder** and a mount that shows both as ordinary directories: **FUSE** on Linux, **WebDAV** on
macOS and Windows.

For the concepts with diagrams, see the site's Learn pages:
[Merkle DAG](https://nomadfs.foreachdeveloper.com/learn/merkle-dag/),
[The swarm folder CRDT](https://nomadfs.foreachdeveloper.com/learn/swarm-crdt/) and
[FUSE, no libfuse](https://nomadfs.foreachdeveloper.com/learn/fuse/). This part of the book is the
code-level companion: files, types and functions.

## 1. Module map

| File | Role |
| :--- | :--- |
| `shares.zig` | `ShareIndex`: the folders this device shares, rescanned every 30 s, less often when a scan takes long. Answers `GET_SHARES`. |
| `scan.zig` | `Scanner`: turns a local folder into a Merkle tree (file DAGs + dir blocks). |
| `scan_cache.zig` | `ScanCache`: what the scanner learned about each file, kept on disk across restarts. |
| `file_index.zig` | `FileIndex`: the folders, files and chunks of one share, in few bytes each. |
| `filestore.zig` | `Filestore`: serves shared files' leaf blocks from the files themselves. |
| `tree.zig` | `Loader`, `listDir`, `resolve`, `readAt`: reads a tree one block at a time. |
| `remote.zig` | `readShareAt`, `Remote`, `MultiRemote`: name a file's likely holders and hand each block to the cluster layer's fetcher; `Remote.shares` (`GET_SHARES`). |
| `manifest.zig` | `Manifest`: the swarm folder's listing, a state-based CRDT. |
| `swarm.zig` | `SwarmFolder`: edits, the 10 s sync loop, reads, and what this device keeps (a keeper provider). |
| `backup.zig` | Folder backup: which members' marked folders to keep, and the merge that keeps what the source deleted. |
| `readahead.zig` | `ReadAhead`: which blocks a reader needs next; its workers fetch them through the fetcher. |
| `fuse.zig` | `Mount`: the Linux FUSE driver, speaking the kernel protocol on `/dev/fuse`. |
| `devices.zig` | `Directory`: the devices a mount shows and their names; FUSE and WebDAV both read it. |

## 2. Where it sits

```mermaid
graph TD
    FUSE["fuse.zig (Mount)"] --> Tree["tree.zig (readAt, listDir)"]
    FUSE --> Swarm["swarm.zig (SwarmFolder)"]
    Swarm --> Manifest["manifest.zig (CRDT)"]
    Swarm --> Remote["remote.zig (holders of a file)"]
    Tree --> Remote
    Remote --> RA["readahead.zig (which blocks next)"]
    Shares["shares.zig (ShareIndex)"] --> Scan["scan.zig (Scanner)"]
    Scan --> Builder["storage/dag/builder.zig"]
    Shares --> Filestore["filestore.zig"]
    Filestore -. "StorageEngine.external" .-> Engine["storage/engine.zig"]
    subgraph cluster["cluster/ — distribution (Chapter 4)"]
        F["fetcher.zig"]
        K["keeper.zig"]
        H["holders.zig"]
    end
    RA --> F
    Remote --> H
    Swarm -- "what to keep" --> K
    K --> F
    F --> Engine
    F --> DHT["net/discovery/node.zig (GET_BLOCK, GET_SHARES, GET_SWARM)"]
```

- Everything below `fs/` is content-addressed: a share or a swarm file is named by a root CID
  ([DAGs](../storage/dag.md)).
- `Remote` reaches a device through `BlockManager.connectTo`, which looks the peer up in the
  routing table or runs a DHT lookup ([lookup](../net/discovery/lookup.md)), then sends
  `GET_BLOCK` ([RPC](../net/discovery/rpc.md)).
- Every block fetched is verified against its CID by `StorageEngine.put` before it is kept, so the
  local store doubles as the cache.

## 3. Wiring in `src/node.zig`

`Node.init` builds the folder layer only when storage is enabled (`[storage] enabled = true`):

1. **Shares.** `fs.ShareIndex.create(...)` installs the filestore as `store.external`, and
   `discovery_node.share_source = index.source()` makes it answer `GET_SHARES`. Each configured
   `share = "Name:/path"` is `register`ed (listed after its first background scan), and
   `index.start()` launches the rescan thread.
2. **Swarm folder.** The manifest lives at `<storage_path>.swarm.json`.
   `fs.SwarmFolder.create(allocator, io, store, connection_manager.node_id, cfg.node.nickname, manifest_path)`
   loads it; `discovery_node.swarm_source = folder.source()` answers `GET_SWARM`;
   `folder.start(block_manager)` starts the sync thread; and `swarm_backup = true` calls
   `folder.setBackup(true)`.
3. **Mount.** The mount is not part of `Node`: `nomadfs --mount <dir>` (`src/main.zig`) and the
   desktop app's **Mount** tab create an `fs.fuse.Mount` over the running node's block manager,
   store and swarm folder.

## 4. Chapters

- [Chapter 5.1: Shared folders and the filestore](./shares.md)
- [Chapter 5.2: The swarm folder](./swarm.md)
- [Chapter 5.3: Folder backup](./backup.md)
- [Chapter 5.4: The FUSE mount](./fuse.md)
- [Chapter 5.5: The WebDAV mount (macOS, Windows)](./webdav.md)

User-facing documentation: [Shared folders & mount](https://nomadfs.foreachdeveloper.com/docs/shared-folders/)
and [Swarm folder](https://nomadfs.foreachdeveloper.com/docs/swarm-folder/).
