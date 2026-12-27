// The Browse discovery map (device-map.js): its reachability log and its
// discovery status line, against a small DOM and a controllable Oriel.
import test from "node:test";
import assert from "node:assert/strict";

class El {
  constructor(id = "") { this.id = id; this.children = []; this.hidden = false; this.dataset = {}; this.attrs = {}; this._text = ""; this.listeners = {}; }
  get textContent() { return this._text + this.children.map((c) => (typeof c === "string" ? c : c.textContent)).join(""); }
  set textContent(v) { this._text = String(v); this.children = []; }
  get lastElementChild() { return this.children.at(-1); }
  append(...nodes) { this.children.push(...nodes); }
  appendChild(node) { this.children.push(node); return node; }
  prepend(node) { this.children.unshift(node); }
  replaceChildren(...nodes) { this._text = ""; this.children = nodes; }
  remove() {}
  setAttribute(k, v) { this.attrs[k] = String(v); }
  addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); }
}
const byId = new Map();
globalThis.document = {
  hidden: false,
  getElementById: (id) => { if (!byId.has(id)) byId.set(id, new El(id)); return byId.get(id); },
  createElement: () => new El(),
  createElementNS: () => new El(),
};
const $ = (id) => document.getElementById(id);

// Each discovery_status call waits until the test answers it.
const calls = [];
globalThis.window = {
  oriel: { invoke: (cmd) => new Promise((resolve) => calls.push({ cmd, resolve })) },
};
const realSetInterval = globalThis.setInterval;
globalThis.setInterval = (...args) => { const t = realSetInterval(...args); t.unref?.(); return t; };
const tick = () => new Promise((r) => setTimeout(r, 0));

const { setRunning, setDevices, devicesTicket } = await import("../frontend/state.js");
const { openDeviceMap, closeDeviceMap, updateDeviceMap } = await import("../frontend/device-map.js");

const laptop = { peer: "p1", trusted: true, label: "Laptop", shares: [] };
const phone = { peer: "p2", trusted: true, label: "Phone", shares: [] };
const tablet = { peer: "p3", trusted: true, label: "Tablet", shares: [] };
const status = (phase, rounds = 0) => ({ phase, completed_rounds: rounds, last_finished_at: 0, last_failed: false });
const log = () => $("device-map-activity").children.map((li) => li.textContent);

setRunning(true, 1);

test("devices already reachable when the map first opens are not logged as arriving", async () => {
  setDevices([laptop, phone], devicesTicket());
  openDeviceMap(() => {});
  assert.deepEqual(log(), []);
  assert.equal($("device-map-peers").children.length, 2);
  setDevices([laptop, phone, tablet], devicesTicket());
  updateDeviceMap();
  assert.equal(log().length, 1);
  assert.match(log()[0], /Tablet became reachable/);
  calls.shift().resolve(status("looking_up"));
  await tick();
  assert.match($("device-map-status").textContent, /Looking for peers/);
  closeDeviceMap();
});

test("a status reply from an earlier opening neither shows nor delays the new one", async () => {
  openDeviceMap(() => {});
  const old = calls.shift();
  closeDeviceMap();
  openDeviceMap(() => {});
  assert.equal(calls.length, 1, "the reopened map asks again at once");
  old.resolve(status("waiting"));
  await tick();
  assert.doesNotMatch($("device-map-status").textContent, /Waiting/);
  calls.shift().resolve(status("maintaining"));
  await tick();
  assert.match($("device-map-status").textContent, /Updating the peer table/);
  closeDeviceMap();
});

test("a null status (no node on the backend) says unavailable, not checking", async () => {
  openDeviceMap(() => {});
  calls.shift().resolve(null);
  await tick();
  assert.equal($("device-map-status").textContent, "Discovery status unavailable");
  closeDeviceMap();
});

test("a node restart while the map is closed clears its log", async () => {
  assert.notEqual(log().length, 0);
  setRunning(true, 2);
  openDeviceMap(() => {});
  assert.deepEqual(log(), []);
  calls.shift().resolve(status("waiting"));
  await tick();
  closeDeviceMap();
});

test("paired devices show at once with their state, and a new connection refreshes the list", async () => {
  setRunning(true, 3);
  let refreshes = 0;
  openDeviceMap(() => {}, () => refreshes++);
  const reply = (state) => ({ ...status("reconnecting"), known: [
    { peer: "p1", label: "Laptop", state, last_seen: 0 },
    { peer: "p2", label: "Phone", state: "offline", last_seen: Date.now() / 1000 - 7200 },
  ] });
  calls.shift().resolve(reply("checking"));
  await tick();
  const nodes = () => $("device-map-peers").children;
  assert.equal($("device-map-empty").hidden, true);
  assert.match(nodes()[0].textContent, /Laptop.*Checking/);
  assert.match(nodes()[1].textContent, /Phone.*Offline.*2 h ago/);
  assert.equal(nodes()[0].children[0].disabled, true);
  assert.equal(refreshes, 0);
  closeDeviceMap();

  openDeviceMap(() => {}, () => refreshes++);
  calls.shift().resolve(reply("connected"));
  await tick();
  assert.equal(refreshes, 1);
  assert.match(nodes()[0].textContent, /Laptop.*Connected/);
  setDevices([laptop], devicesTicket());
  updateDeviceMap();
  assert.equal(nodes().length, 2, "a reachable device is shown once");
  assert.match(nodes()[0].textContent, /Laptop.*Paired/);
  assert.ok(!nodes()[0].children[0].disabled);
  closeDeviceMap();

  // It went away: not to be opened, though the slower list still has it.
  openDeviceMap(() => {});
  calls.shift().resolve(reply("offline"));
  await tick();
  assert.equal(nodes().length, 2);
  assert.match(nodes()[0].textContent, /Laptop.*Offline/);
  assert.equal(nodes()[0].children[0].disabled, true);
  closeDeviceMap();
});
