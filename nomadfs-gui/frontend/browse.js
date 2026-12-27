// ---- Devices: browse other devices' shares ----

import { $, snack, svg, ICONS, drawCrumbs, listLoading, listLoaded } from "./core.js";
import { formatSize, formatDate } from "./format.js";
import { fileType, iconFor } from "./file-types.js";
import { row } from "./overlays.js";
import { FileTable } from "./file-table.js";
import { syncBack, registerUp } from "./back.js";
import { isRunning, devices, setDevices, devicesTicket, onDevicesChange, onNodeChange, connectedKey, deviceTitle, deviceBadge } from "./state.js";
import { openDeviceMap, closeDeviceMap, updateDeviceMap } from "./device-map.js";
import { fileMenu } from "./file-actions.js";
import { downloadFile, downloadFolder } from "./downloads.js";
import { openPreview, closePreview } from "./preview.js";
import { openDetails, openDeviceInfo } from "./about.js";

const { invoke } = window.oriel;

// The current location: [] = device list; [{device}] = its shares;
// then one {name, cid} per folder below the share.
let path = [];
let devicesView = "list";
let emptyText = "";

function openDevice(d) {
  path = [{ name: deviceTitle(d), device: d }];
  showLocation();
}

export function syncDevicesView() {
  const root = path.length === 0;
  const map = root && devicesView === "map";
  $("devices-views").hidden = !root;
  $("devices-view-list").setAttribute("aria-pressed", String(!map));
  $("devices-view-map").setAttribute("aria-pressed", String(map));
  $("remote-scroll").hidden = map;
  $("remote-empty").hidden = map || !emptyText;
  $("devices-map").hidden = !map;
  if (map && document.body.dataset.view === "browse") openDeviceMap(openDevice, pollDevices);
  else closeDeviceMap();
}

// One request at a time; asked again meanwhile, it runs once more after.
let polling = false;
let pollAgain = false;
async function pollDevices() {
  if (!isRunning() || document.hidden) return;
  if (polling) { pollAgain = true; return; }
  polling = true;
  do {
    pollAgain = false;
    const ticket = devicesTicket();
    try { setDevices(await invoke("remote_devices", null), ticket); } catch {}
  } while (pollAgain && isRunning());
  polling = false;
}

function renderCrumbs() {
  $("remote-head").hidden = path.length === 0;
  $("device-about").hidden = path.length === 0;
  $("browse-tools").hidden = path.length === 0;
  syncDevicesView();
  renderNavDevices();
  const parts = [{ label: "Devices" }, ...path.map((p) => ({ label: p.name }))];
  drawCrumbs($("crumbs"), parts.map((part, i) => ({ ...part, go: () => { path = path.slice(0, i); showLocation(); } })));
  syncBack();
}

function setEmpty(text) {
  emptyText = text || "";
  const el = $("remote-empty");
  el.hidden = !emptyText || !$("devices-map").hidden;
  el.textContent = emptyText;
}

/** Draws rows for the devices into a box, but only when `key`, all that they
 *  show, is new or something else was drawn there. Replies differ each time in
 *  what no row shows (when a share was last scanned), and a redraw starts the
 *  rows' animations over: together, a page that never stops painting.
 *  `draw(arrived)` returns the rows; `arrived(peer)`: not in the last ones. */
function rowDrawer() {
  let lastKey = null;
  let first = null;
  let peers = new Set();
  return (box, key, draw) => {
    if (key === lastKey && box.children[0] === first) return;
    const rows = draw((peer) => !peers.has(peer));
    box.replaceChildren(...rows);
    lastKey = key;
    first = rows[0];
    peers = new Set(devices().map((d) => d.peer));
  };
}
const drawNavRows = rowDrawer();
const drawListRows = rowDrawer();
/** The device as the last reply had it: a row may be older. */
const latest = (d) => devices().find((x) => x.peer === d.peer) ?? d;

/** Reachable devices in the drawer, like a file manager's locations. */
function renderNavDevices() {
  const box = $("nav-devices");
  if (!box) return;
  const current = document.body.dataset.view === "browse" && path.length ? path[0].device.peer : null;
  const key = JSON.stringify([current, devices().map((d) => [d.peer, deviceTitle(d)])]);
  drawNavRows(box, key, (arrived) => devices().map((d) => {
    const b = document.createElement("button");
    b.className = arrived(d.peer) ? "nav-item arrived" : "nav-item";
    if (d.peer === current) b.classList.add("active");
    b.appendChild(svg(ICONS.device));
    const label = document.createElement("span");
    label.textContent = deviceTitle(d);
    b.appendChild(label);
    const dot = document.createElement("span");
    dot.className = "dot";
    b.appendChild(dot);
    b.addEventListener("click", () => {
      path = [{ name: label.textContent, device: latest(d) }];
      ctx.setView("browse");
      showLocation();
    });
    return b;
  }));
}

// Each navigation in Browse gets a number; a response for an older one
// (the user moved on while it loaded) is dropped instead of drawn.
let browseNav = 0;
// What Browse shows now ("devices", or the path), to tell a new place from
// a refresh of the same one (which keeps its rows while it reloads).
let browseShowing = "";

function busy(on) {
  $("remote-refresh").classList.toggle("spin", on);
}

// Right after the node starts, peers are still being dialed: retry the
// empty device list a few times before settling on "none reachable".
let deviceRetries = 0;

async function showDevices() {
  path = [];
  renderCrumbs();
  const nav = ++browseNav;
  if (!isRunning()) {
    busy(false);
    browseShowing = "";
    drawDeviceList();
    return;
  }
  const list = $("remote-list");
  if (browseShowing !== "devices") {
    setEmpty("");
    listLoading(list);
  }
  busy(true);
  const ticket = devicesTicket();
  try {
    setDevices(await invoke("remote_devices", null), ticket);
  } catch (err) {
    // Keep what we had: the node session check clears it when the node goes.
    if (nav === browseNav) snack(`Devices failed: ${err}`);
  }
  if (nav !== browseNav) return;
  browseShowing = "devices";
  busy(false);
  listLoaded(list);
  drawDeviceList();
  if (!devices().length && isRunning() && deviceRetries < 5) {
    deviceRetries++;
    setTimeout(() => { if (path.length === 0 && browseShowing === "devices") showDevices(); }, 2000);
  } else if (devices().length) {
    deviceRetries = 0;
  }
}

/** The device list from the cache: drawn by showDevices, and again whenever
 *  the cache changes while the list is what Browse shows. */
function drawDeviceList() {
  const list = $("remote-list");
  if (!isRunning() || !devices().length) {
    drawListRows(list, "", () => []);
    setEmpty(isRunning() ? "No devices reachable yet. Add one under Connect devices."
      : "Start the node, then add your other devices under Connect devices.");
    return;
  }
  setEmpty("");
  const rows = devices().map((d) => {
    const total = d.shares.reduce((s, x) => s + x.size, 0);
    const fpShort = d.fingerprint ? d.fingerprint.slice(0, 9) : (d.peer ? d.peer.slice(0, 8) : "");
    const sharesText = d.shares.length
      ? `${d.shares.length} shared folder${d.shares.length === 1 ? "" : "s"} · ${formatSize(total)}`
      : "Shares nothing yet";
    const qualifier = (!d.trusted && d.nickname) ? ` · claims to be "${d.nickname}"` : "";
    return { d, title: deviceTitle(d), meta: `${deviceBadge(d)} · ${fpShort}${qualifier} · ${sharesText}` };
  });
  drawListRows(list, JSON.stringify(rows.map((r) => [r.d.peer, r.title, r.meta])), (arrived) => rows.map(({ d, title, meta }) => row({
    icon: "device",
    iconClass: arrived(d.peer) ? "device arrived" : "device",
    headline: title,
    meta,
    onClick: () => openDevice(latest(d)),
    actions: [{ icon: "info", label: `About ${title}`, run: () => openDeviceInfo(title, d.peer) }],
  })));
}

// What the open location lists: { device, shares } (shares: a device's top
// level, whose entries are its shared folders).
let browse = null;

let browseTable = null; // built when the screen installs (the constructor wires the DOM)

// The table itself and the two screen buttons attach once, in installBrowse.
function buildBrowseTable() {
  browseTable = new FileTable({
    view: "browse",
    tools: $("browse-tools"),
    head: $("remote-head"),
    list: $("remote-list"),
    columns: [
      { key: "type", label: "Type", cls: "th-type" },
      { key: "size", label: "Size", cls: "th-size" },
      { key: "mtime", label: "Modified", cls: "th-date" },
    ],
    storageKey: "browseSort",
    actions: 2,
    setEmpty: (text) => setEmpty(text),
    emptyText: () => browse?.shares ? "This device shares nothing yet."
      : path.at(-1)?.pending ? "Not indexed yet: the device is still scanning this share. Check back soon."
      : "Empty folder.",
    renderRow: (e, files) => browseRow(e, files),
  });
}

function browseRow(e, files) {
  const { device, shares } = browse;
  if (e.dir) {
    // A share's first scan lists folders it hasn't reached yet: empty,
    // without a date.
    const pending = !e.mtime && !e.size;
    const canDownload = !pending && !!e.cid;
    const fetchFolder = () => downloadFolder(device, e);
    return row({
      icon: "folder",
      iconClass: "folder",
      headline: e.name,
      meta: pending ? "Indexing…" : shares ? `${formatSize(e.size)} · updated ${formatDate(e.mtime)}` : formatSize(e.size),
      cols: {
        type: pending ? "" : "Folder",
        size: pending ? "Indexing…" : formatSize(e.size),
        date: pending ? "" : formatDate(e.mtime),
      },
      onClick: () => { path.push({ name: e.name, cid: e.cid, pending }); showLocation(); },
      menu: canDownload ? [{ icon: "download", label: "Download folder", run: fetchFolder }] : null,
      actions: canDownload ? [{ icon: "download", label: "Download folder", run: fetchFolder }] : [],
    });
  }
  const fetchIt = () => downloadFile(device, e);
  return row({
    icon: iconFor(e.name, false),
    headline: e.name,
    meta: `${formatSize(e.size)} · ${formatDate(e.mtime)}`,
    cols: {
      type: fileType(e.name, false),
      size: formatSize(e.size),
      date: formatDate(e.mtime),
    },
    onClick: () => openPreview(deviceSource(device), files, files.indexOf(e)),
    menu: deviceSource(device).menu(e),
    actions: [
      { icon: "info", label: `Details of ${e.name}`, run: () => openDetails(e.name, { cid: e.cid, peer: device.peer }) },
      { icon: "download", label: "Download", run: fetchIt },
    ],
  });
}

async function showLocation() {
  if (path.length === 0) return showDevices();
  renderCrumbs();
  const nav = ++browseNav;
  const device = path[0].device;
  const where = [device.peer, ...path.slice(1).map((p) => p.name)].join("/");

  if (path.length === 1) {
    busy(false);
    browse = { device, shares: true };
    browseShowing = where;
    listLoaded($("remote-list"));
    browseTable.show(device.shares.map((sh) => ({ ...sh, dir: true })));
    return;
  }

  const here = path[path.length - 1];
  if (browseShowing !== where) {
    setEmpty("");
    listLoading($("remote-list"));
  }
  busy(true);
  let entries;
  try {
    entries = await invoke("browse", { peer: device.peer, cid: here.cid });
  } catch (err) {
    if (nav !== browseNav) return;
    busy(false);
    listLoaded($("remote-list"));
    $("remote-list").replaceChildren();
    setEmpty(`Couldn't open ${here.name}: ${err}`);
    browseShowing = "";
    return;
  }
  if (nav !== browseNav) return;
  busy(false);
  listLoaded($("remote-list"));
  browse = { device, shares: false };
  browseShowing = where;
  browseTable.show(entries);
}

/** Where a preview reads from: a device's share... */
function deviceSource(device) {
  const source = {
    read: (e, offset, len) => invoke("read_range", { peer: device.peer, cid: e.cid, offset, len }),
    mediaUrl: (e, external = false, network = "") => invoke("media_url", { kind: "device", id: device.peer, cid: e.cid, size: e.size, name: e.name, external, network }),
    download: (e) => downloadFile(device, e),
    menu: (e) => fileMenu(source, e, { cid: e.cid, peer: device.peer }),
  };
  return source;
}
/** ...or the swarm folder (the device that added it, then anyone). */

/** Reloads the open folder as it is now: a share's root changes with every
 *  edit (and while a first scan fills it in), so the path is walked again
 *  by name from the device's current share list. */
async function refreshLocation() {
  const snapshot = [...path];
  const nav = ++browseNav;
  const peer = snapshot[0].device.peer;
  busy(true);
  try {
    const fresh = (await invoke("remote_devices", null)).find((d) => d.peer === peer);
    if (nav !== browseNav) return;
    if (!fresh) throw new Error("the device isn't reachable");
    const walked = [{ ...snapshot[0], device: fresh }];
    let entries = fresh.shares.map((sh) => ({ ...sh, dir: true }));
    for (const step of snapshot.slice(1)) {
      const e = entries.find((x) => x.dir && x.name === step.name);
      if (!e) break; // gone: stop at the deepest folder still there
      walked.push({ name: e.name, cid: e.cid, pending: !e.mtime && !e.size });
      if (walked.length < snapshot.length) {
        entries = await invoke("browse", { peer, cid: e.cid });
        if (nav !== browseNav) return;
      }
    }
    if (path[0]?.device.peer !== peer) return;
    path = walked;
  } catch (err) {
    if (nav !== browseNav) return;
    snack(`Couldn't refresh: ${err.message || err}`);
  } finally {
    if (nav === browseNav) busy(false);
  }
  if (nav === browseNav && path[0]?.device.peer === peer) showLocation();
}

/** A device's page lists its shares from the cache: follow a newer reply
 *  (a share added, removed or grown) without waiting for Refresh. */
function refreshOpenDevice() {
  const open = path[0].device;
  const fresh = devices().find((d) => d.peer === open.peer);
  if (!fresh || JSON.stringify(fresh.shares) === JSON.stringify(open.shares)) return;
  path[0] = { ...path[0], device: fresh };
  showLocation();
}

/** Wiring attaches once, from app.js: the device watcher, the two Browse
 *  buttons, and Back's last provider. */
let ctx = null; // injected: instal deps from the root

export function installBrowse({ setView, nodeState }) {
  ctx = { setView, nodeState };
  buildBrowseTable();
  for (const view of ["list", "map"]) {
    $(`devices-view-${view}`).addEventListener("click", () => {
      devicesView = view;
      syncDevicesView();
      syncBack();
    });
  }
  // One place reacts to the device cache, whoever refreshed it (this screen,
  // its poll, Settings) and whatever changed (a device, a name, its shares).
  onDevicesChange(() => {
    renderNavDevices();
    updateDeviceMap();
    if (browseShowing === "devices" && path.length === 0) drawDeviceList();
    else if (path.length === 1) refreshOpenDevice();
  });
  onNodeChange(updateDeviceMap); // the map says when the node starts or stops
  $("device-about").addEventListener("click", () => { if (path.length) openDeviceInfo(path[0].name, path[0].device.peer); });
  $("remote-refresh").addEventListener("click", () => (path.length ? refreshLocation() : showDevices()));
  registerUp({
    depth: () => path.length + Number(devicesView === "map") + Number((document.body.dataset.view || "browse") !== "browse"),
    up: () => {
      const view = document.body.dataset.view || "browse";
      if (view !== "browse") { ctx.setView("browse"); if (path.length) showLocation(); }
      else if (path.length) { path.pop(); path.length ? showLocation() : showDevices(); }
      else if (devicesView === "map") { devicesView = "list"; syncDevicesView(); syncBack(); $("devices-view-list").focus(); }
    },
  });
  // Devices come and go (a phone wakes, a laptop rejoins): keep the drawer's
  // list current, and the Browse list when it shows the devices.
  setInterval(() => { if (!polling) pollDevices(); }, 60000);
  // That asks every device. Which ones are connected, this one knows: a
  // change there is worth asking at once (the open map looks by itself).
  let connected = "";
  onNodeChange(() => { connected = ""; });
  let looking = false;
  setInterval(async () => {
    if (looking || !isRunning() || document.hidden || !$("devices-map").hidden) return;
    looking = true;
    try {
      const status = await invoke("discovery_status", null);
      const now = connectedKey(status);
      if (now !== connected) {
        connected = now;
        pollDevices();
      }
    } catch {} finally { looking = false; }
  }, 2000);
}

export { renderNavDevices, showDevices, showLocation };

/** For app.js: is Browse inside a folder (nav items re-show the devices). */
export const browsePath = () => path;

/** For app.js: the node just started; retry the empty device list again. */
export function resetDeviceRetries() { deviceRetries = 0; }

