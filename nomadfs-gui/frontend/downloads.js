// ---- Downloads: what was saved, where, and how far a copy has got ----

import { $, snack, copyText, mimeFor } from "./core.js";
import { formatSize, formatDate, errText } from "./format.js";
import { iconFor } from "./file-types.js";
import { row, askDialog } from "./overlays.js";
import { openPreview, closePreview } from "./preview.js";
import { isRunning } from "./state.js";

const { invoke } = window.oriel;

function goToDownloads() {
  closePreview();
  ctx.setView("downloads");
}

/** Starts a download (it runs in the background; Downloads follows it).
 *  Resolves to "started", "running" (already downloading), "busy" (too many
 *  running; try later) or "failed". */
async function startDownload(command, args) {
  const wantItem = command.endsWith("_folder") ? "folder" : "file";
  const wantSource = args.peer ?? args.author_id ?? args.dir;
  const stillRunning = [...downloads.values()].find((d) => {
    if (d.state !== "running" || (d.item || "file") !== wantItem || d.name !== args.name) return false;
    if (args.dir !== undefined) return d.kind === "swarm" && d.dir === args.dir;
    if (d.source_id !== wantSource) return false;
    return !args.cid || !d.cid || d.cid === args.cid;
  });
  if (stillRunning) {
    snack(`${args.name} is already downloading`, 4000, goToDownloads);
    return "running";
  }
  try {
    const d = mergeDownload(await invoke(command, args));
    renderDownloads();
    snack(`Downloading ${d.name} · tap to see it in Downloads`, 5000, goToDownloads);
    return "started";
  } catch (err) {
    const name = String(err).replace(/^Error:\s*/, "");
    snack(`Couldn't download ${args.name}: ${START_ERRORS[name] || errText(err)}`, 5000, goToDownloads);
    return name === "TooManyDownloads" ? "busy" : "failed";
  }
}

const TERMINAL = new Set(["done", "failed", "canceled"]);

/** What a start error means to the person. */
const START_ERRORS = {
  TooManyDownloads: "Wait for a running download to finish",
};

/** Keeps what Downloads already knows about `d.id`: an event can report the
 *  end before the start reply arrives, and that end must not go back to
 *  running. */
function mergeDownload(d) {
  const known = downloads.get(d.id);
  if (known && (isOlder(d.rev, known.rev) || (TERMINAL.has(known.state) && !TERMINAL.has(d.state)))) return known;
  downloads.set(d.id, d);
  return d;
}

function isOlder(rev, currentRev) {
  return (rev ?? 0) < (currentRev ?? 0);
}

function downloadFile(device, entry) {
  return startDownload("download", { peer: device.peer, cid: entry.cid, name: entry.name, size: entry.size });
}

function downloadFolder(device, entry) {
  return startDownload("download_folder", { peer: device.peer, cid: entry.cid, name: entry.name });
}

function isFolder(d) { return d.item === "folder"; }


const downloads = new Map(); // id → a download, as downloads_list gives it

/** A finished download plays and previews from its saved file. */
const downloadSource = {
  read: (e, offset, len) => invoke("download_read_range", { id: e.id, offset, len }),
  mediaUrl: (e, external = false) => invoke("media_url", { kind: "download", id: String(e.id), size: e.size, name: e.name, external }),
  download: () => showDownloadsFolder(),
  menu: (d) => downloadMenu(d),
};

let downloadsFolder = "";
let listRequest = 0;
let appliedListRequest = 0;

async function loadDownloads() {
  const request = ++listRequest;
  const knownIds = new Set(downloads.keys());
  try {
    const list = await invoke("downloads_list", null);
    if (request < appliedListRequest) return;
    appliedListRequest = request;
    const listedIds = new Set();
    for (const d of list) {
      listedIds.add(d.id);
      if (!knownIds.has(d.id) || downloads.has(d.id)) mergeDownload(d);
    }
    // Only evict rows that were present when the request went out.
    for (const id of knownIds) {
      if (!listedIds.has(id)) downloads.delete(id);
    }
    downloadsFolder ||= await invoke("downloads_dir", null);
    $("downloads-where").textContent = `Saved in ${downloadsFolder}`;
  } catch (err) {
    snack(`Couldn't load downloads: ${errText(err)}`);
  }
  renderDownloads();
}

/** The download progress events and the two Downloads buttons attach once,
 *  from app.js. */
let ctx = null; // injected deps from the root

export function installDownloads({ setView, nodeState }) {
  ctx = { setView, nodeState };
  window.oriel.listen?.("download://progress", ({ id, rev, exists, done, size, state, error, item, files_done, files_total, failed }) => {
    const d = downloads.get(id);
    if (!d) return loadDownloads();
    const was = d.state;
    // A late running tick never undoes an end.
    if (isOlder(rev, d.rev) || (TERMINAL.has(was) && state === "running")) return;
    // At the same revision the list looked at the disk later than this event.
    const sameRev = (rev ?? 0) === (d.rev ?? 0) && TERMINAL.has(was);
    Object.assign(d, { rev, done, size, state, error });
    if (item !== undefined) d.item = item;
    if (files_done !== undefined) d.files_done = files_done;
    if (files_total !== undefined) d.files_total = files_total;
    if (failed !== undefined) d.failed = failed;
    if (state !== "running") {
      if (!sameRev) d.exists = exists ?? (state === "done");
      if (was === "running" && state === "done") snack(downloadDoneSnack(d), 6000, goToDownloads);
      if (was === "running" && state === "failed") snack(`${d.name} failed: ${error}`, 6000, goToDownloads);
      return renderDownloads();
    }
    updateDownloadRow(d);
  });
  $("downloads-folder").addEventListener("click", showDownloadsFolder);
  $("downloads-clear").addEventListener("click", async () => {
    await invoke("downloads_clear", null).catch((err) => snack(`${err}`));
    loadDownloads();
  });
}

/** The downloads folder in the system's file manager (Files on Android). */
function showDownloadsFolder() {
  invoke("downloads_open_folder", null).catch((err) => snack(`Couldn't open the folder: ${err}`));
}

/** Opens a finished folder download in the system's file manager. */
function openDownloadedFolder(d) {
  invoke("download_open_folder", { id: d.id }).catch((err) => {
    const name = String(err).replace(/^Error:\s*/, "");
    snack(name === "Changed"
      ? `${d.path} isn't the folder that was downloaded any more (moved or replaced)`
      : `Couldn't open the folder: ${err}`, 7000);
  });
}

/** The saved file in the app the system picks for it. */
function openDownloadElsewhere(d) {
  invoke("download_open", { id: d.id, mime: mimeFor(d.name) }).catch((err) => snack(`Couldn't open it: ${err}`));
}

function downloadProgressText(d) {
  if (isFolder(d)) {
    const total = d.files_total || 0;
    const doneFiles = d.files_done || 0;
    if (!total && !d.size && !d.done) return "Preparing folder…";
    const parts = [`${doneFiles} of ${total} file${total === 1 ? "" : "s"}`];
    if (d.size) parts.push(`${formatSize(d.done)} of ${formatSize(d.size)}`);
    else if (d.done) parts.push(`${formatSize(d.done)}`);
    if (d.failed) parts.push(`${d.failed} failed`);
    return parts.join(" · ");
  }
  if (!d.size) return `${formatSize(d.done)}`;
  const pct = Math.min(100, Math.floor((d.done / d.size) * 100));
  return `${formatSize(d.done)} of ${formatSize(d.size)} · ${pct}%`;
}

function downloadDoneSnack(d) {
  if (!isFolder(d)) return `${d.name} downloaded · tap to open Downloads`;
  const total = d.files_total || 0;
  const files = `${total} file${total === 1 ? "" : "s"}`;
  const detail = d.failed ? `${files}, ${failedItems(d.failed)}` : files;
  return `${d.name} downloaded (${detail}) · tap to open Downloads`;
}

function downloadMeta(d) {
  if (d.state === "running") return downloadProgressText(d);
  if (d.state === "done") {
    if (!d.exists) return `Moved or deleted · was ${d.path}`;
    if (isFolder(d)) {
      const total = d.files_total || 0;
      const parts = [`${total} file${total === 1 ? "" : "s"}`, formatSize(d.size)];
      if (d.failed) parts.push(d.error || failedItems(d.failed));
      parts.push(formatDate(d.finished), d.path);
      return parts.join(" · ");
    }
    return `${formatSize(d.size)} · ${formatDate(d.finished)} · ${d.path}`;
  }
  if (d.state === "canceled") {
    if (isFolder(d) && d.files_total) {
      return `Canceled · ${d.files_done || 0} of ${d.files_total} file${d.files_total === 1 ? "" : "s"} · ${formatSize(d.done)} of ${formatSize(d.size)}`;
    }
    return `Canceled · ${formatSize(d.done)} of ${formatSize(d.size)}`;
  }
  return `Failed: ${d.error || "unknown error"}`;
}

function failedItems(count) {
  return `${count} item${count === 1 ? "" : "s"} couldn't be downloaded`;
}

function retryDownload(d) {
  if (isFolder(d)) {
    return d.kind === "swarm"
      ? startDownload("swarm_download_folder", { dir: d.dir || d.name, name: d.name })
      : startDownload("download_folder", { peer: d.source_id, cid: d.cid, name: d.name });
  }
  return d.kind === "swarm"
    ? startDownload("swarm_download", { cid: d.cid, author_id: d.source_id, name: d.name, size: d.size })
    : startDownload("download", { peer: d.source_id, cid: d.cid, name: d.name, size: d.size });
}

async function removeDownload(d, deleteFile) {
  const what = isFolder(d) ? `${d.path} and everything in it will be deleted from this device.` : `${d.path} will be deleted from this device.`;
  if (deleteFile && !(await askDialog({ title: `Delete ${d.name}?`, text: what, confirm: "Delete", danger: true }))) return;
  try {
    await invoke("download_remove", { id: d.id, delete_file: deleteFile });
    downloads.delete(d.id);
    renderDownloads();
  } catch (err) {
    const name = String(err).replace(/^Error:\s*/, "");
    if (name === "Changed") {
      // Taken off the list, but what is at its path now isn't the folder
      // that was downloaded (or that wasn't recorded), so it stays.
      snack(`${d.path} changed since it was downloaded, so it wasn't deleted; it's off the list`, 7000);
    } else if (name === "RemovalInProgress") {
      snack("It's already being deleted");
    } else {
      snack(`Couldn't remove it: ${errText(err)}`);
    }
    await loadDownloads();
  }
}

function playable(d) { return d.state === "done" && d.exists && !isFolder(d); }

function downloadRow(d, files) {
  const stillRunning = d.state === "running";
  const folder = isFolder(d);
  const ready = d.state === "done" && d.exists;
  const actions = stillRunning
    ? [{ icon: "remove", label: `Cancel ${d.name}`, run: () => invoke("download_cancel", { id: d.id }).catch((err) => snack(`${err}`)) }]
    : ready
      ? folder
        ? [{ icon: "folder", label: "Open folder", run: () => openDownloadedFolder(d) }]
        : [
          { icon: "open_in", label: "Open in another app", run: () => openDownloadElsewhere(d) },
          { icon: "folder", label: "Show in folder", run: showDownloadsFolder },
        ]
      : [
        { icon: "download", label: `Download ${d.name} again`, run: () => retryDownload(d) },
        { icon: "remove", label: "Remove from the list", run: () => removeDownload(d, false) },
      ];
  const li = row({
    menu: downloadMenu(d),
    icon: folder ? "folder" : iconFor(d.name, false),
    iconClass: folder ? "folder" : "",
    headline: d.name,
    meta: downloadMeta(d),
    onClick: ready ? (folder ? () => openDownloadedFolder(d) : () => openPreview(downloadSource, files, files.indexOf(d))) : null,
    actions,
  });
  li.dataset.download = d.id;
  return decorateDownloadRow(li, d);
}

/** A download's menu (its row's right-click, the viewer's ⋮). */
function downloadMenu(d) {
  const folder = isFolder(d);
  const ready = d.state === "done" && d.exists;
  if (d.state === "running") return [{ icon: "remove", label: "Cancel", run: () => invoke("download_cancel", { id: d.id }).catch((err) => snack(`${err}`)) }];
  return [
    ...(ready
      ? folder
        ? [
          { icon: "folder", label: "Open folder", run: () => openDownloadedFolder(d) },
          { icon: "copy", label: "Copy path", run: () => copyText(d.path, "Path copied") },
        ]
        : [
          { icon: "open_in", label: "Open in another app", run: () => openDownloadElsewhere(d) },
          { icon: "folder", label: "Show in folder", run: showDownloadsFolder },
          { icon: "copy", label: "Copy path", run: () => copyText(d.path, "Path copied") },
        ]
      : [{ icon: "download", label: "Download again", run: () => retryDownload(d) }]),
    "-",
    { icon: "remove", label: "Remove from the list", run: () => removeDownload(d, false), changes: true },
    ...(ready ? [{ icon: "trash", label: folder ? "Delete the folder" : "Delete the file", run: () => removeDownload(d, true), danger: true, changes: true }] : []),
    // A folder interrupted part way (NomadFS stopped) leaves what it saved.
    ...(folder && !ready && d.exists ? [{ icon: "trash", label: "Delete what was saved", run: () => removeDownload(d, true), danger: true, changes: true }] : []),
  ];
}

/** A failed download's red line; a running one's progress bar. */
function decorateDownloadRow(li, d) {
  const stillRunning = d.state === "running";
  const meta = li.querySelector(".meta");
  if (d.state === "failed") meta.classList.add("dl-failed");
  if (stillRunning) {
    const bar = document.createElement("span");
    bar.className = "dl-progress";
    meta.after(bar);
    paintProgress(li, d);
  }
  return li;
}

function paintProgress(li, d) {
  const bar = li.querySelector(".dl-progress");
  if (!bar) return;
  bar.classList.toggle("indeterminate", !d.size);
  bar.style.setProperty("--p", d.size ? `${Math.min(100, (d.done / d.size) * 100)}%` : "0%");
}

/** A running copy's row, updated in place (no re-render every tick). */
function updateDownloadRow(d) {
  const li = $("downloads-list").querySelector(`li[data-download="${d.id}"]`);
  if (!li) return renderDownloads();
  li.querySelector(".meta").textContent = downloadProgressText(d);
  paintProgress(li, d);
}

function renderDownloads() {
  const all = [...downloads.values()].sort((a, b) => b.id - a.id);
  const running = all.filter((d) => d.state === "running").length;
  for (const badge of document.querySelectorAll("[data-downloads-badge]")) {
    badge.hidden = running === 0;
    badge.textContent = String(running);
  }
  if (document.body.dataset.view !== "downloads") return;
  const files = all.filter(playable);
  $("downloads-list").replaceChildren(...all.map((d) => downloadRow(d, files)));
  $("downloads-empty").hidden = all.length > 0;
  $("downloads-clear").hidden = !all.some((d) => d.state !== "running");
}

export { loadDownloads, startDownload, downloadFile, downloadFolder, isFolder, downloadProgressText, downloadMeta, downloadDoneSnack };
