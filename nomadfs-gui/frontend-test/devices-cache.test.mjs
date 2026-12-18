// The reachable-devices cache in state.js: several screens fetch the list and
// their replies land out of order, so stale replies must not win, and the
// screens redraw from one change notification.
import test from "node:test";
import assert from "node:assert/strict";
import { devices, devicesTicket, setDevices, onDevicesChange, setRunning } from "../frontend/state.js";

const laptop = { peer: "p1", trusted: true, label: "Laptop", shares: [] };
const phone = { peer: "p2", trusted: true, label: "Phone", shares: [] };

setRunning(true, 1);

test("an older reply landing after a newer one is dropped", () => {
  const poll = devicesTicket(); // the 10 s poll starts first...
  const refresh = devicesTicket(); // ...then the user presses Refresh
  assert.equal(setDevices([laptop], refresh), true);
  assert.equal(setDevices([laptop, phone], poll), false, "the poll's older snapshot is refused");
  assert.deepEqual(devices().map((d) => d.peer), ["p1"]);
});

test("listeners run when anything in the list changes, shares included, and only then", () => {
  let calls = 0;
  const stop = onDevicesChange(() => calls++);
  setDevices([laptop], devicesTicket());
  assert.equal(calls, 0, "same list: no redraw");
  setDevices([{ ...laptop, shares: [{ name: "Music", size: 10 }] }], devicesTicket());
  assert.equal(calls, 1, "a first share is a change even though the peers are the same");
  stop();
});

test("a new node session clears the cache and refuses replies from the old one", () => {
  setDevices([laptop, phone], devicesTicket());
  const inFlight = devicesTicket();
  let calls = 0;
  const stop = onDevicesChange(() => calls++);
  setRunning(true, 2); // the swarm key rotated: the node reopened
  assert.deepEqual(devices(), []);
  assert.equal(calls, 1, "screens hear that the old devices are gone");
  assert.equal(setDevices([laptop], inFlight), false, "a reply from the old session is dropped");
  assert.deepEqual(devices(), []);
  assert.equal(setDevices([phone], devicesTicket()), true);
  stop();
});

test("stopping the node clears the cache", () => {
  setDevices([laptop], devicesTicket());
  setRunning(false, 2);
  assert.deepEqual(devices(), []);
  setRunning(true, 3);
});
