/*
 * nomadfs.h - C ABI for the NomadFS mobile shared library (libnomadfs.so).
 *
 * Rules:
 *  - Every export returns a numeric status (0 = ok) or a nullable handle /
 *    string; no Zig panics cross the boundary.
 *  - Strings are NUL-terminated; inputs are caller-owned, returned
 *    strings must be released with `nomadfs_free`.
 *  - Calls on one handle are thread-safe. Folder transfers can run
 *    alongside other calls, including cancellation.
 *  - `nomadfs_node_run` spawns its own thread; stop it (or free the node)
 *    before the host unloads the library.
 */
#ifndef NOMADFS_H
#define NOMADFS_H

#include <stdint.h>

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Maximum reassembled file size: 4 GiB. */
#define NOMADFS_MAX_FILE_BYTES 4294967296ULL

#define NOMADFS_OK 0 /* The operation completed. A folder summary can report partial failures. */
#define NOMADFS_INVALID_ARGUMENT 1 /* An argument or handle is invalid. */
#define NOMADFS_STORAGE_DISABLED 2 /* The required storage is disabled. */
#define NOMADFS_UNAVAILABLE 3 /* The service or required data is temporarily unavailable. */
#define NOMADFS_FILE_TOO_LARGE 4 /* The file exceeds the size limit. */
#define NOMADFS_NOT_FOUND 5 /* The requested item was not found. */
#define NOMADFS_CANCELED 6 /* A folder transfer was canceled. */
#define NOMADFS_ALREADY_EXISTS 7 /* The destination already exists. */
#define NOMADFS_FOLDER_TOO_LARGE 8 /* The folder exceeds size or depth limits. */
#define NOMADFS_INTERNAL_ERROR 9 /* An unexpected failure occurred. */
#define NOMADFS_NO_SPACE 10 /* The disk or storage quota is full. */
#define NOMADFS_PERMISSION_DENIED 11 /* Access to the path was denied. */
#define NOMADFS_INVALID_DATA 12 /* The source contains invalid or unsupported data. */
#define NOMADFS_OUT_OF_MEMORY 13 /* Allocation failed. See the folder summary contract below. */

typedef struct NomadNode NomadNode; /* opaque handle */

const char *nomadfs_version(void);

/* Creates a node from a nomadfs.conf path and wires storage, identity and
 * trust stores. Returns NULL on a bad or missing config. */
NomadNode *nomadfs_node_new(const char *config_path);

/* Cancels folder transfers before waiting for in-flight calls, then joins
 * threads and releases the config.
 * Do not reuse the handle after free; its address may be reused. */
void nomadfs_node_free(NomadNode *node);

/* Binds the TCP listener before returning; accepts run in the background.
 * Repeat calls while running are no-ops. After stop or a startup failure,
 * run returns NOMADFS_UNAVAILABLE; create a new node to restart. */
int nomadfs_node_run(NomadNode *node);

/* Cancels folder transfers, disables new copies and joins the listener. */
int nomadfs_node_stop(NomadNode *node);

/* Connects to comma-separated tcp://host:port bootstrap peers in a
 * background thread (the node keeps its own copy). */
int nomadfs_node_bootstrap(NomadNode *node, const char *urls_csv);

/* Chunks the file at `in_path` into the DAG, stores it locally, announces
 * the root CID and writes a 64-hex-character CID string.
 * Returns NULL when the write could not reach its provider-record quorum
 * (e.g. while offline); the blocks stay local either way. Free the CID with
 * nomadfs_free. */
char *nomadfs_put_file(NomadNode *node, const char *in_path);

/* Reassembles the file rooted at the 64-hex-character `cid` into
 * `out_path`, fetching missing blocks from holder records first, then from
 * the peers closest to the CID. Creates or truncates the output.
 * Rejects malformed CIDs and files larger than NOMADFS_MAX_FILE_BYTES. */
int nomadfs_get_file(NomadNode *node, const char *cid, const char *out_path);

typedef struct NomadCancel NomadCancel;

/* Returns an unset token, or NULL on allocation failure. */
NomadCancel *nomadfs_cancel_new(void);
/* Sets the token permanently. May be called from another thread. */
void nomadfs_cancel_set(NomadCancel *cancel);
/* Free only after all calls using the token have returned. */
void nomadfs_cancel_free(NomadCancel *cancel);

/* Runs synchronously on the calling thread. Progress counts attempted files and may
 * roll back bytes for a failed file. The callback may call
 * nomadfs_cancel_folders, but must not free its own node. */
typedef void (*nomadfs_folder_progress_fn)(void *ctx, uint32_t files_done, uint32_t files_total,
                                          uint64_t bytes_done, uint64_t bytes_total);

/* Recursively copies a swarm path ("" means root) or a shared directory
 * (64 hex characters each for peer ID and directory CID). The destination
 * must not exist and its parent must exist. Blocks for the whole copy.
 * Call off the UI thread. Pass NULL for no progress or no caller token.
 * A set token cancels even before registration. Pass one token per copy
 * for independent cancellation.
 * out_summary_json is required. Free any returned string with nomadfs_free.
 * {"files":N,"bytes":N,"failed":N,"failed_paths":[...],
 *  "first_error":null or "ErrorName","cleanup_failed":false or true}
 * Partial failures return NOMADFS_OK with failed > 0 and at most 20 paths.
 * The failed_paths entries are display strings and may contain escapes.
 * NOMADFS_OUT_OF_MEMORY with a NULL summary means the copy completed
 * and the destination was left in place, but the summary could not be allocated.
 * Fatal errors return a status and may also return a summary. If the core
 * returns a fatal error after creating the destination, it attempts cleanup. */
int nomadfs_get_swarm_folder(NomadNode *node, const char *dir, const char *out_dir,
                            NomadCancel *cancel, nomadfs_folder_progress_fn progress,
                            void *ctx, char **out_summary_json);
int nomadfs_get_share_folder(NomadNode *node, const char *peer_hex, const char *dir_cid_hex,
                            const char *out_dir, NomadCancel *cancel, nomadfs_folder_progress_fn progress,
                            void *ctx, char **out_summary_json);

/* Requests cancellation of all current folder transfers on this handle.
 * Returns immediately. Later transfers without a set token can still run. */
int nomadfs_cancel_folders(NomadNode *node);

/* Writes this node's device ID (64 hex characters + NUL) into `out`. */
int nomadfs_node_device_id(NomadNode *node, unsigned char *out, size_t out_len);

/* The read cache (blocks fetched from other devices only to be read,
 * evicted least recently used first): bytes, blocks and the limit in bytes
 * (0 = none). Any output pointer may be NULL. */
int nomadfs_cache_info(NomadNode *node, uint64_t *out_bytes, uint64_t *out_blocks, uint64_t *out_limit);

/* Empties the read cache; the bytes freed go to `out_freed` (may be NULL).
 * Blocks this device keeps (its writes, backups) are not touched. */
int nomadfs_cache_clear(NomadNode *node, uint64_t *out_freed);

/* Sets the running node's read cache limit in MiB; 0 removes the limit. */
int nomadfs_cache_set_limit(NomadNode *node, uint64_t limit_mb);

/* The photos timeline: every picture and film in the swarm folder below
 * `folder` (NULL or "": all of it), newest first, as JSON:
 *   {"generation":N,"total":N,"photos":N,"videos":N,
 *    "mtimes":[seconds,...],"folders":[{"path":"...","count":N},...]}
 * `mtimes` has every item's modified time in the timeline's order;
 * `folders` the folders they are in, two levels deep. NULL on failure.
 * Free the string with nomadfs_free. */
char *nomadfs_photos_index_json(NomadNode *node, const char *folder);

/* `count` items (500 at most) of that timeline from `start`, as JSON:
 *   {"generation":N,"total":N,"items":[{"index":N,"path":"...",
 *    "name":"...","cid":"hex","author":"hex","size":N,"mtime":seconds,
 *    "kind":"photo|video|heic|raw","thumb":"ready|none|unknown"}]}
 * `generation` is the index's: once the folder changed since then the
 * answer is {"error":"Stale"} and the index must be asked for again; 0
 * takes the timeline as it is now. NULL on any other failure. Free the
 * string with nomadfs_free. */
char *nomadfs_photos_json(NomadNode *node, const char *folder, uint64_t generation, uint32_t start, uint32_t count);

/* Writes the thumbnail (a small JPEG, 320 pixels on its long edge) of the
 * swarm folder file with the 64-hex-character content ID `cid_hex` to
 * `out_path`, created or truncated. `author_hex` is the item's "author"
 * in the photos JSON (NULL when unknown). The thumbnail is made from the
 * file when all of it is on this device, and kept; the file itself is
 * never downloaded for it.
 *   NOMADFS_OK           written
 *   NOMADFS_NOT_FOUND    none can be made of this file (show a placeholder)
 *   NOMADFS_UNAVAILABLE  being made, or the file isn't on this device:
 *                        ask again later */
int nomadfs_thumbnail(NomadNode *node, const char *cid_hex, const char *author_hex, const char *out_path);

/* Releases a string returned by this API. */
void nomadfs_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif /* NOMADFS_H */
