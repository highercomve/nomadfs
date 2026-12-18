import { $, ICONS, svg } from "./core.js";
import { devices, deviceBadge, deviceTitle, isRunning, isStarting, nodeSession } from "./state.js";

const phases = {
  waiting: "Waiting for the next discovery round",
  bootstrapping: "Connecting to bootstrap peers…",
  reconnecting: "Reconnecting to known peers…",
  looking_up: "Looking for peers…",
  maintaining: "Updating the peer table…",
};

let openPeer = null;
let timer;
// Each opening counts: a status reply from an earlier opening is not shown,
// and does not hold back this one's first request.
let opening = 0;
let pendingOpening = -1;
let session;
let previous = new Map();
let graphKey;
const clock = new Intl.DateTimeFormat(undefined, { timeStyle: "medium" });

export function openDeviceMap(onOpen) {
  if (openPeer) return;
  openPeer = onOpen;
  opening++;
  // Another node session's log is not this one's. Devices already reachable
  // when the map opens did not just arrive, so they are not logged.
  if (session !== nodeSession()) clearActivity();
  session = nodeSession();
  previous = new Map(isRunning() ? devices().map((d) => [d.peer, deviceTitle(d)]) : []);
  updateDeviceMap();
  pollDiscovery();
  timer = setInterval(pollDiscovery, 1000);
}

export function closeDeviceMap() {
  if (!openPeer) return;
  openPeer = null;
  clearInterval(timer);
}

export function updateDeviceMap() {
  if (!openPeer) return;
  const peers = isRunning() ? [...devices()].sort((a, b) => deviceTitle(a).localeCompare(deviceTitle(b)) || a.peer.localeCompare(b.peer)) : [];
  const current = new Map(peers.map((d) => [d.peer, deviceTitle(d)]));
  if (session !== nodeSession() || !isRunning()) {
    session = nodeSession();
    clearActivity();
    previous = new Map();
    showDiscovery(null);
  }
  for (const [peer, title] of current) {
    if (!previous.has(peer)) addActivity(title, "became reachable");
  }
  for (const [peer, title] of previous) {
    if (!current.has(peer)) addActivity(title, "became unreachable");
  }
  previous = current;
  $("device-map-empty").hidden = !isRunning() || peers.length > 0;
  const key = JSON.stringify(peers.map((d) => [d.peer, deviceTitle(d), deviceBadge(d)]));
  if (key === graphKey) return;
  graphKey = key;
  $("device-map-peers").replaceChildren(...peers.map(peerNode));
}

function peerNode(peer) {
  const item = document.createElement("li");
  const button = document.createElement("button");
  button.type = "button";
  button.dataset.trusted = String(peer.trusted === true);
  const label = document.createElement("span");
  const name = document.createElement("strong");
  name.textContent = deviceTitle(peer);
  const state = document.createElement("small");
  state.textContent = deviceBadge(peer);
  label.append(name, state);
  button.append(svg(ICONS.device), label);
  button.addEventListener("click", () => openPeer?.(devices().find((d) => d.peer === peer.peer) ?? peer));
  item.append(button);
  return item;
}

function clearActivity() {
  $("device-map-activity").replaceChildren();
  $("device-map-activity-empty").hidden = false;
}

function addActivity(title, change) {
  const activity = $("device-map-activity");
  const item = document.createElement("li");
  const time = document.createElement("time");
  const now = new Date();
  time.dateTime = now.toISOString();
  time.textContent = clock.format(now);
  item.append(time, `${title} ${change}`);
  activity.prepend(item);
  if (activity.children.length > 8) activity.lastElementChild.remove();
  $("device-map-activity-empty").hidden = true;
}

function showDiscovery(status) {
  const state = $("device-map-status");
  let label = "Node offline";
  if (isStarting()) label = "Starting the node…";
  if (isRunning()) label = status ? phases[status.phase] ?? "Discovery status unavailable" : "Checking discovery status…";
  if (state.textContent !== label) state.textContent = label;
  state.dataset.phase = status?.phase ?? "offline";
  $("device-map-round").textContent = status?.last_finished_at
    ? `Round ${status.completed_rounds} ${status.last_failed ? "failed" : "finished"} at ${clock.format(status.last_finished_at * 1000)}`
    : "";
}

async function pollDiscovery() {
  if (!openPeer || pendingOpening === opening || document.hidden || !isRunning()) return;
  const requestedSession = nodeSession();
  const requestedOpening = opening;
  const isCurrent = () => openPeer && opening === requestedOpening && isRunning() && requestedSession === nodeSession();
  pendingOpening = requestedOpening;
  let status = null;
  try {
    status = await window.oriel.invoke("discovery_status", null);
  } catch {}
  finally {
    if (pendingOpening === requestedOpening) pendingOpening = -1;
  }
  if (!isCurrent()) return;
  // null: the backend has no running node (the page has yet to hear it stopped).
  showDiscovery(status);
  if (!status) $("device-map-status").textContent = "Discovery status unavailable";
}
