import test from "node:test";
import assert from "node:assert/strict";
import { doc, all } from "./fake-dom.mjs";

// Minimal DOM + Oriel harness (built on fake-dom.mjs) so downloads.js can be
// imported and exercised end-to-end in Node.
const byId = new Map();
const invoked = [];
const listeners = new Map();

function patchNode(n) {
  n.style ||= { setProperty(k, v) { this[k] = v; } };
  n.dataset ||= {};
  n.hidden ??= false;
  n.title ??= "";
  n.disabled ??= false;
  n.focus ||= () => {};
  n._classes ||= new Set();
  n.classList ||= {
    add(...cs) { for (const c of cs) { n._classes.add(c); n.className = [...n._classes].join(" "); } },
    remove(...cs) { for (const c of cs) { n._classes.delete(c); n.className = [...n._classes].join(" "); } },
    toggle(c, on) {
      const want = on === undefined ? !n._classes.has(c) : !!on;
      if (want) n._classes.add(c); else n._classes.delete(c);
      n.className = [...n._classes].join(" ");
      return want;
    },
    contains(c) { return n._classes.has(c); },
  };
  const syncClasses = () => {
    n._classes = new Set(String(n.className || "").split(/\s+/).filter(Boolean));
  };
  n.setAttribute ||= (k, v) => { n.attrs[k] = String(v); if (k === "class") { n.className = String(v); syncClasses(); } };
  n.removeAttribute ||= (k) => { delete n.attrs[k]; };
  n.appendChild ||= (c) => { n.append(c); return c; };
  n.replaceChildren ||= (...nodes) => { n.children = []; n.append(...nodes); };
  n.after ||= (node) => {
    if (!n.parent) return;
    const i = n.parent.children.indexOf(n);
    node.parent = n.parent;
    n.parent.children.splice(i + 1, 0, node);
  };
  n.remove ||= () => {
    if (!n.parent) return;
    const i = n.parent.children.indexOf(n);
    if (i >= 0) n.parent.children.splice(i, 1);
    n.parent = null;
  };
  n.querySelector ||= (sel) => n.querySelectorAll(sel)[0] || null;
  n.querySelectorAll ||= (sel) => {
    const nodes = all(n);
    if (sel.startsWith(".")) {
      const cls = sel.slice(1);
      return nodes.filter((el) => {
        const list = String(el.className || "").split(/\s+/);
        return list.includes(cls) || el._classes?.has(cls);
      });
    }
    const m = sel.match(/^li\[data-download="([^"]+)"\]$/);
    if (m) return nodes.filter((el) => el.tag === "li" && String(el.dataset?.download) === m[1]);
    return [];
  };
  n.closest ||= () => null;
  n.getBoundingClientRect ||= () => ({ left: 0, top: 0, right: 0, bottom: 0 });
  return n;
}

function makeEl(tag) {
  return patchNode(doc.createElement(tag));
}

function getEl(id) {
  if (!byId.has(id)) {
    const el = makeEl("div");
    el.id = id;
    byId.set(id, el);
  }
  return byId.get(id);
}

let invokeHandler = async () => ({});

// Unref timers created by snack() so the test process exits immediately.
const realSetTimeout = globalThis.setTimeout;
globalThis.setTimeout = (...args) => {
  const t = realSetTimeout(...args);
  t?.unref?.();
  return t;
};

globalThis.document = {
  body: patchNode(doc.createElement("body")),
  getElementById: getEl,
  createElement: makeEl,
  createElementNS: (_ns, tag) => makeEl(tag),
  createTextNode: (t) => doc.createTextNode(t),
  createDocumentFragment: () => doc.createDocumentFragment(),
  querySelectorAll: () => [],
  addEventListener: () => {},
  activeElement: null,
};
document.body.dataset.view = "downloads";

globalThis.window = {
  oriel: {
    invoke: async (cmd, args) => {
      invoked.push([cmd, args]);
      return invokeHandler(cmd, args);
    },
    listen: (ev, fn) => { listeners.set(ev, fn); },
    openExternal: async () => {},
    platform: { os: "linux" },
  },
  addEventListener: () => {},
  innerWidth: 1024,
  innerHeight: 768,
};
globalThis.localStorage = { getItem: () => null, setItem: () => {} };
globalThis.innerWidth = window.innerWidth;
globalThis.innerHeight = window.innerHeight;
globalThis.history = { pushState() {}, go() {} };

const {
  installDownloads,
  loadDownloads,
  startDownload,
  downloadFolder,
  isFolder,
  downloadProgressText,
  downloadMeta,
  downloadDoneSnack,
} = await import("../frontend/downloads.js");

installDownloads({ setView: () => {}, nodeState: () => ({}) });

test("isFolder distinguishes folder downloads from file and legacy entries", () => {
  assert.equal(isFolder({ item: "folder" }), true);
  assert.equal(isFolder({ item: "file" }), false);
  assert.equal(isFolder({}), false);
});

test("downloadProgressText formats folder planning, file counts, bytes, and failures", () => {
  assert.equal(
    downloadProgressText({ item: "folder", files_done: 0, files_total: 0, done: 0, size: 0, failed: 0 }),
    "Preparing folder…",
  );
  assert.equal(
    downloadProgressText({ item: "folder", files_done: 12, files_total: 40, done: 1024 * 1024, size: 4 * 1024 * 1024, failed: 0 }),
    "12 of 40 files · 1.0 MB of 4.0 MB",
  );
  assert.equal(
    downloadProgressText({ item: "folder", files_done: 12, files_total: 40, done: 1024, size: 2048, failed: 3 }),
    "12 of 40 files · 1.0 KB of 2.0 KB · 3 failed",
  );
  assert.equal(
    downloadProgressText({ item: "folder", files_done: 0, files_total: 1, done: 0, size: 512, failed: 0 }),
    "0 of 1 file · 0 B of 512 B",
  );
  assert.equal(
    downloadProgressText({ item: "folder", files_done: 1, files_total: 1, done: 512, size: 512, failed: 1 }),
    "1 of 1 file · 512 B of 512 B · 1 failed",
  );
  assert.equal(
    downloadProgressText({ item: "file", done: 512, size: 1024 }),
    "512 B of 1.0 KB · 50%",
  );
});

test("downloadDoneSnack formats file and folder completion with and without failures", () => {
  assert.equal(
    downloadDoneSnack({ name: "report.pdf", item: "file" }),
    "report.pdf downloaded · tap to open Downloads",
  );
  assert.equal(
    downloadDoneSnack({ name: "Photos", item: "folder", files_total: 40, failed: 0 }),
    "Photos downloaded (40 files) · tap to open Downloads",
  );
  assert.equal(
    downloadDoneSnack({ name: "Note", item: "folder", files_total: 1, failed: 0 }),
    "Note downloaded (1 file) · tap to open Downloads",
  );
  assert.equal(
    downloadDoneSnack({ name: "Trip", item: "folder", files_total: 40, failed: 2 }),
    "Trip downloaded (40 files, 2 items couldn't be downloaded) · tap to open Downloads",
  );
});

test("downloadMeta formats folder done, partial failures, moved, canceled, and failed states", () => {
  const done = downloadMeta({
    item: "folder", state: "done", exists: true,
    files_total: 10, size: 2048, failed: 0, finished: 0, path: "/tmp/NomadFS/Docs",
  });
  assert.match(done, /^10 files · 2\.0 KB · .* · \/tmp\/NomadFS\/Docs$/);

  const partial = downloadMeta({
    item: "folder", state: "done", exists: true,
    files_total: 10, size: 2048, failed: 2, error: "2 items couldn't be downloaded (first: holder offline)",
    finished: 0, path: "/tmp/NomadFS/Docs",
  });
  assert.match(partial, /10 files · 2\.0 KB · 2 items couldn't be downloaded \(first: holder offline\)/);

  const partialNoErr = downloadMeta({
    item: "folder", state: "done", exists: true,
    files_total: 10, size: 2048, failed: 2, error: "",
    finished: 0, path: "/tmp/NomadFS/Docs",
  });
  assert.match(partialNoErr, /2 items couldn't be downloaded/);

  assert.equal(
    downloadMeta({ item: "folder", state: "done", exists: false, path: "/tmp/gone" }),
    "Moved or deleted · was /tmp/gone",
  );
  assert.equal(
    downloadMeta({ item: "folder", state: "canceled", files_done: 3, files_total: 10, done: 1024, size: 4096 }),
    "Canceled · 3 of 10 files · 1.0 KB of 4.0 KB",
  );
  assert.equal(
    downloadMeta({ item: "folder", state: "failed", error: "disk full" }),
    "Failed: disk full",
  );
});

test("folder downloads dedupe by source, track progress, and open via download_open_folder without preview", async () => {
  invoked.length = 0;
  let nextId = 10;
  invokeHandler = async (cmd, args) => {
    if (cmd === "swarm_download_folder") {
      return {
        id: ++nextId, name: args.name, path: `/tmp/${args.name}`, folder: "/tmp",
        size: 0, done: 0, state: "running", error: "", started: 1, finished: 0,
        kind: "swarm", source_id: "", cid: "", dir: args.dir, exists: false,
        item: "folder", files_total: 0, files_done: 0, failed: 0,
      };
    }
    if (cmd === "download_folder") {
      return {
        id: ++nextId, name: args.name, path: `/tmp/${args.name}`, folder: "/tmp",
        size: 0, done: 0, state: "running", error: "", started: 1, finished: 0,
        kind: "device", source_id: args.peer, cid: args.cid, dir: "", exists: false,
        item: "folder", files_total: 0, files_done: 0, failed: 0,
      };
    }
    return null;
  };

  // Start swarm folder download, then attempt duplicate of same dir.
  await startDownload("swarm_download_folder", { dir: "Trips/2024", name: "2024" });
  await startDownload("swarm_download_folder", { dir: "Trips/2024", name: "2024" });
  assert.equal(invoked.length, 1);
  assert.deepEqual(invoked[0], ["swarm_download_folder", { dir: "Trips/2024", name: "2024" }]);
  assert.match(getEl("snackbar").textContent, /already downloading/);

  // A different swarm path with the same folder name is allowed.
  await startDownload("swarm_download_folder", { dir: "Work/2024", name: "2024" });
  assert.equal(invoked.length, 2);

  // Device share folder download and duplicate guard.
  await downloadFolder({ peer: "peer-1" }, { cid: "cid-dir-1", name: "Docs" });
  await downloadFolder({ peer: "peer-1" }, { cid: "cid-dir-1", name: "Docs" });
  assert.equal(invoked.length, 3);
  assert.deepEqual(invoked[2], ["download_folder", { peer: "peer-1", cid: "cid-dir-1", name: "Docs" }]);

  // Progress event updates row in place with file/byte counts and failed count.
  const onProgress = listeners.get("download://progress");
  assert.ok(onProgress, "download://progress listener registered");
  onProgress({
    id: 11, done: 2048, size: 4096, state: "running", error: "",
    item: "folder", files_done: 2, files_total: 5, failed: 1,
  });
  const row11 = getEl("downloads-list").querySelector('li[data-download="11"]');
  assert.ok(row11);
  assert.equal(row11.querySelector(".meta").textContent, "2 of 5 files · 2.0 KB of 4.0 KB · 1 failed");

  // Completion event triggers done snack and renders a clickable folder row.
  onProgress({
    id: 11, done: 4096, size: 4096, state: "done", error: "",
    item: "folder", files_done: 5, files_total: 5, failed: 1,
  });
  assert.equal(getEl("snackbar").textContent, "2024 downloaded (5 files, 1 item couldn't be downloaded) · tap to open Downloads");

  const doneRow = getEl("downloads-list").querySelector('li[data-download="11"]');
  assert.ok(doneRow.querySelector(".folder"), "folder row uses folder icon class");

  // Clicking the finished folder opens it in the file manager (not preview).
  invoked.length = 0;
  doneRow.fire("click", { target: doneRow, preventDefault() {} });
  assert.deepEqual(invoked, [["download_open_folder", { id: 11 }]]);
});

// The real Info shape (downloads.zig infoLocked): a swarm folder has
// source_id "" and its swarm path in `dir`.
function swarmFolderInfo(id, args, state = "running") {
  return {
    id, name: args.name, path: `/tmp/${args.name}`, folder: "/tmp",
    size: 0, done: 0, state, error: "", started: 1, finished: 0,
    kind: "swarm", source_id: "", cid: "", dir: args.dir, exists: false,
    item: "folder", files_total: 0, files_done: 0, failed: 0,
  };
}

test("nested swarm folders retry and dedupe by their swarm path, not their name", async () => {
  invoked.length = 0;
  let nextId = 100;
  invokeHandler = async (cmd, args) => swarmFolderInfo(++nextId, args);
  assert.equal(await startDownload("swarm_download_folder", { dir: "A/Photos", name: "Photos" }), "started");
  // Same leaf name, another folder: not a duplicate.
  assert.equal(await startDownload("swarm_download_folder", { dir: "B/Photos", name: "Photos" }), "started");
  assert.equal(await startDownload("swarm_download_folder", { dir: "A/Photos", name: "Photos" }), "running");
  assert.equal(invoked.length, 2);

  // It fails; "Download again" asks for the nested path, not the leaf name.
  const onProgress = listeners.get("download://progress");
  onProgress({ id: 101, done: 0, size: 0, state: "failed", error: "Canceled", item: "folder", files_done: 0, files_total: 0, failed: 0 });
  const failedRow = getEl("downloads-list").querySelector('li[data-download="101"]');
  invoked.length = 0;
  const again = failedRow.querySelectorAll(".icon-btn").find((btn) => btn.title === "Download Photos again");
  assert.ok(again, "failed row offers Download again");
  again.fire("click", { target: again, preventDefault() {}, stopPropagation() {} });
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(invoked[0], ["swarm_download_folder", { dir: "A/Photos", name: "Photos" }]);
});

test("a start reply never brings a download that already ended back to running", async () => {
  const onProgress = listeners.get("download://progress");
  invokeHandler = async (_cmd, args) => swarmFolderInfo(500, args);
  await startDownload("swarm_download_folder", { dir: "C/Late", name: "Late" });
  onProgress({ id: 500, done: 10, size: 10, state: "done", error: "", item: "folder", files_done: 1, files_total: 1, failed: 0 });
  const meta = () => getEl("downloads-list").querySelector('li[data-download="500"]').querySelector(".meta").textContent;
  assert.match(meta(), /^1 file · /);
  // A start reply for the same id that arrives after the end event.
  await startDownload("swarm_download_folder", { dir: "C/Other", name: "Other" });
  assert.match(meta(), /^1 file · /);
  // And a late running tick doesn't undo the end either.
  onProgress({ id: 500, done: 5, size: 10, state: "running", error: "", item: "folder", files_done: 0, files_total: 1, failed: 0 });
  assert.match(meta(), /^1 file · /);
});

test("too many running folder downloads: the start says busy and why", async () => {
  invokeHandler = async () => { throw new Error("TooManyDownloads"); };
  assert.equal(await startDownload("swarm_download_folder", { dir: "D/Big", name: "Big" }), "busy");
  assert.match(getEl("snackbar").textContent, /Wait for a running download to finish/);
});

test("a failed disk delete reloads downloads and keeps the folder available to retry", async () => {
  const folder = { ...swarmFolderInfo(600, { dir: "D/Keep", name: "Keep" }, "done"), exists: true };
  invokeHandler = async (cmd) => {
    if (cmd === "downloads_list") return [folder];
    if (cmd === "download_remove") throw new Error("AccessDenied");
    if (cmd === "downloads_dir") return "/tmp";
    throw new Error(`Unexpected command: ${cmd}`);
  };
  await loadDownloads();
  invoked.length = 0;
  const currentRow = () => getEl("downloads-list").querySelector('li[data-download="600"]');
  const event = { clientX: 20, clientY: 20, stopPropagation() {}, preventDefault() {} };
  currentRow().fire("contextmenu", event);
  const remove = document.body.querySelectorAll(".row-menu-item").find((btn) => btn.textContent === "Delete the folder");
  assert.ok(remove);
  remove.fire("click", event);
  await new Promise((r) => setImmediate(r));
  getEl("ask-form").onsubmit(event);
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(invoked, [["download_remove", { id: 600, delete_file: true }], ["downloads_list", null]]);
  assert.ok(currentRow());
  assert.match(getEl("snackbar").textContent, /Couldn't remove it/);
});

test("a delayed list reply keeps a terminal event and a newly started row", async () => {
  const existing = swarmFolderInfo(700, { dir: "E/Existing", name: "Existing" });
  const fresh = swarmFolderInfo(701, { dir: "E/Fresh", name: "Fresh" });
  invokeHandler = async () => [{ ...existing }];
  await loadDownloads();

  let reply;
  invokeHandler = async (cmd) => {
    if (cmd === "downloads_list") return new Promise((resolve) => { reply = resolve; });
    if (cmd === "swarm_download_folder") return fresh;
    throw new Error(`Unexpected command: ${cmd}`);
  };
  const loading = loadDownloads();
  listeners.get("download://progress")({
    id: 700, done: 10, size: 10, state: "done", error: "", item: "folder", files_done: 1, files_total: 1, failed: 0,
  });
  await startDownload("swarm_download_folder", { dir: fresh.dir, name: fresh.name });
  reply([existing]);
  await loading;

  const list = getEl("downloads-list");
  assert.match(list.querySelector('li[data-download="700"]').querySelector(".meta").textContent, /^1 file · /);
  assert.ok(list.querySelector('li[data-download="701"]'));
});

test("a delayed running snapshot and tick preserve newer folder counters", async () => {
  const row = { ...swarmFolderInfo(800, { dir: "F/Progress", name: "Progress" }), rev: 1 };
  invokeHandler = async () => [{ ...row }];
  await loadDownloads();

  let reply;
  invokeHandler = async () => new Promise((resolve) => { reply = resolve; });
  const loading = loadDownloads();
  const onProgress = listeners.get("download://progress");
  const newer = { ...row, rev: 3, done: 40, size: 100, files_done: 2, files_total: 5 };
  onProgress(newer);
  reply([row]);
  await loading;

  const meta = () => getEl("downloads-list").querySelector('li[data-download="800"]').querySelector(".meta").textContent;
  assert.equal(meta(), "2 of 5 files · 40 B of 100 B");
  onProgress({ ...newer, rev: 2, done: 20, files_done: 1 });
  assert.equal(meta(), "2 of 5 files · 40 B of 100 B");
  onProgress({ ...newer, rev: 4, done: 30 });
  assert.equal(meta(), "2 of 5 files · 30 B of 100 B");
});

test("a same-revision end event keeps the list's view of the disk", async () => {
  const row = { ...swarmFolderInfo(801, { dir: "F/Moved", name: "Moved" }), state: "done", rev: 5, exists: false };
  invokeHandler = async () => [{ ...row }];
  await loadDownloads();
  const onProgress = listeners.get("download://progress");
  onProgress({ ...row, exists: true });
  const meta = () => getEl("downloads-list").querySelector('li[data-download="801"]').querySelector(".meta").textContent;
  assert.match(meta(), /Moved or deleted/);
});

test("a duplicate removal explains that deletion is already underway", async () => {
  const folder = { ...swarmFolderInfo(900, { dir: "G/Delete", name: "Delete" }, "done"), exists: true };
  invokeHandler = async (cmd) => {
    if (cmd === "downloads_list") return [folder];
    if (cmd === "download_remove") throw new Error("RemovalInProgress");
    throw new Error(`Unexpected command: ${cmd}`);
  };
  await loadDownloads();
  const row = getEl("downloads-list").querySelector('li[data-download="900"]');
  const event = { clientX: 20, clientY: 20, stopPropagation() {}, preventDefault() {} };
  row.fire("contextmenu", event);
  const remove = document.body.querySelectorAll(".row-menu-item").find((btn) => btn.textContent === "Delete the folder");
  assert.ok(remove);
  remove.fire("click", event);
  await new Promise((r) => setImmediate(r));
  getEl("ask-form").onsubmit(event);
  await new Promise((r) => setImmediate(r));
  assert.equal(getEl("snackbar").textContent, "It's already being deleted");
});
