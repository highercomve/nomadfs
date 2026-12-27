// The app-wide node state, shared by the screens: whether the node runs,
// the reachable devices, this copy's config path.

export function isRunning() {
  return running;
}
/** `session` (node_state's) moves on every node open and close: a restart
 *  the page missed still fires the listeners, though `running` stays true. */
export function setRunning(v, session = nodeSessionId) {
  const changed = v !== running || session !== nodeSessionId;
  const newSession = session !== nodeSessionId;
  running = v;
  nodeSessionId = session;
  // Another node's devices are not this one's: forget them before anyone redraws.
  if (newSession || !v) clearDevices();
  if (changed) for (const cb of nodeListeners) cb();
}
let running = false;

/** The node session the page last saw (null before the first node_state). */
export function nodeSession() {
  return nodeSessionId;
}
let nodeSessionId = null;

// The app starts the node itself at boot: until that settles, a screen
// that needs it shows that it's loading, not that the node is stopped.
let starting = true;
export function isStarting() {
  return starting && !running;
}
export function setStarting(v) {
  const was = isStarting();
  starting = v;
  if (isStarting() !== was) for (const cb of nodeListeners) cb();
}
const nodeListeners = new Set();
/** `cb()` whenever the node starts, stops, restarts, or stops starting. */
export function onNodeChange(cb) {
  nodeListeners.add(cb);
  return () => nodeListeners.delete(cb);
}

// The reachable devices, as the last `remote_devices` reply said. Several
// screens fetch them (Browse, its 10 s poll, Settings) and their replies can
// land out of order, so each fetch takes a ticket first: a reply older than
// one already applied, or from another node session, is dropped.
export function devices() {
  return deviceList;
}
/** Take before calling `remote_devices`; pass to `setDevices` with its reply. */
export function devicesTicket() {
  return { seq: ++deviceSeq, session: nodeSessionId };
}
/** Applies a `remote_devices` reply; false when the ticket is stale. Listeners
 *  run only when the list (peers, names, trust, shares) actually changed. */
export function setDevices(list, ticket) {
  if (ticket.seq < deviceApplied || ticket.session !== nodeSessionId) return false;
  deviceApplied = ticket.seq;
  const key = JSON.stringify(list);
  deviceList = list;
  if (key !== deviceKey) {
    deviceKey = key;
    for (const cb of deviceListeners) cb();
  }
  return true;
}
function clearDevices() {
  deviceApplied = ++deviceSeq; // replies already in flight are stale now
  deviceList = [];
  if (deviceKey !== "[]") {
    deviceKey = "[]";
    for (const cb of deviceListeners) cb();
  }
}
const deviceListeners = new Set();
/** `cb()` whenever the reachable devices change. */
export function onDevicesChange(cb) {
  deviceListeners.add(cb);
  return () => deviceListeners.delete(cb);
}
let deviceList = [];
let deviceKey = "[]";
let deviceSeq = 0;
let deviceApplied = 0;

let configPath = null;

/** Reads or creates the config lazily; every settings call goes through it. */
export async function ensureConfig() {
  if (!configPath) configPath = (await window.oriel.invoke("ensure_config", null)).path;
  return configPath;
}

/** Which paired devices a `discovery_status` reply says are connected: when
 *  it changes, the reachable list is out of date. */
export const connectedKey = (status) => (status?.known ?? []).filter((d) => d.state === "connected").map((d) => d.peer).sort().join();

/** The mount's folder names: a paired device's label, or an unpaired device's claimed nickname with a
 *  fingerprint suffix, so an unpaired device never shows a paired device's name. */
export const deviceTitle = (d) => d.mount_name || (d.trusted === true ? d.label : `Device ${d.fingerprint ? d.fingerprint.slice(0, 9) : (d.peer ? d.peer.slice(0, 8) : "")}`);
export const deviceBadge = (d) => (d.trusted === true) ? "Paired" : "Not paired";
