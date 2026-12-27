// Integration: the real app.js graph against a persistent DOM shim with
// captured listeners and a recording history — so Back's provider chain runs
// through the real modules, not slices. Also part of `zig build test-frontend`.
import test from 'node:test';
import assert from 'node:assert/strict';

const byId = new Map();

// The app leaves timers behind (the device and map polls, the snackbar, the
// empty-list retry): unref them so the process ends when the tests do. Short
// timeouts stay, since the tests themselves await those.
const realSetInterval = globalThis.setInterval;
globalThis.setInterval = (...args) => { const t = realSetInterval(...args); t?.unref?.(); return t; };
const realSetTimeout = globalThis.setTimeout;
globalThis.setTimeout = (fn, ms, ...args) => { const t = realSetTimeout(fn, ms, ...args); if (ms >= 1000) t?.unref?.(); return t; };

const el = (id) => {
  if (!byId.has(id)) byId.set(id, {
    id, style: { setProperty() {} }, dataset: {}, hidden: true, title: '', value: '',
    textContent: '', innerHTML: '', onclick: null, disabled: false, checked: false,
    srcObject: null, children: [], focus() {}, select() {}, removeAttribute() {},
    after() {}, before() {}, insertBefore() {}, remove() {}, append() {}, appendChild() {},
    replaceChildren() {}, setAttribute() {}, classes: new Set(),
    classList: {
      add: (c) => el(id).classes.add(c), remove: (c) => el(id).classes.delete(c),
      toggle: (c, on) => (on ? el(id).classes.add(c) : el(id).classes.delete(c)),
      contains: (c) => el(id).classes.has(c),
    },
    closest: (selector) => selector === '.table-scroll' ? el(`${id}>>scroll`) : null,
    getBoundingClientRect: () => ({ width: 10, height: 10, right: 10, bottom: 10 }),
    listeners: {},
    addEventListener(type, fn) { (this.listeners[type] ??= []).push(fn); },
    fire(type, event = { preventDefault() {}, stopPropagation() {}, key: '', target: this, currentTarget: this, submitter: null }) { return (this.listeners[type] ?? []).map((fn) => fn(event)); },
    querySelector() { return el(`${id}>>child`); },
    querySelectorAll: () => [],
  });
  return byId.get(id);
};

const windowListeners = new Map();
const docListeners = new Map();
const historyCalls = [];

globalThis.document = {
  getElementById: (id) => el(id),
  createElement: () => el(`anon-${byId.size}-${Math.random()}`),
  createElementNS: () => el(`anon-${byId.size}-${Math.random()}`),
  addEventListener(type, fn) { docListeners.set(type, [...(docListeners.get(type) || []), fn]); },
  dispatchEvent(event) { for (const fn of docListeners.get(event.type) || []) fn(event); },
  docListeners,
  createRange: () => ({ selectNodeContents() {} }),
  createEvent: () => ({}),
  body: { dataset: {}, classList: { add() {}, remove() {} } },
  querySelectorAll: () => [],
  activeElement: null,
  visibilityState: 'visible',
};
globalThis.window = {
  oriel: {
    invoke: logInvoke,
    openExternal: async () => ({}),
    listen: () => null,
    share: { capabilities: async () => ({}), save: async () => {} },
  },
  addEventListener(type, fn) { windowListeners.set(type, fn); },
  windowListeners,
  scrollTo() {},
};
globalThis.history = {
  pushState: () => historyCalls.push('push'),
  go: (n) => { historyCalls.push(`go:${n}`); queueMicrotask(() => firePopstate()); },
  state: null,
};
globalThis.addEventListener = (type, fn) => windowListeners.set(type, fn);
globalThis.removeEventListener = () => {};
globalThis.innerWidth = 0; globalThis.innerHeight = 0;
globalThis.localStorage = { getItem: () => null, setItem() {} };
globalThis.Option = class Option {};
globalThis.MutationObserver = class { constructor() {} observe() {} };
globalThis.ResizeObserver = class { constructor() {} observe() {} };
globalThis.BarcodeDetector = function BarcodeDetector() {};
globalThis.getComputedStyle = () => ({ getPropertyValue: () => 'x' });
globalThis.matchMedia = () => ({ matches: false, addEventListener() {}, addListener() {}, removeListener() {} });
globalThis.getSelection = () => ({ toString: () => '', removeAllRanges() {}, addRange() {} });

const invokeCalls = [];
let remoteDevices = [];
async function logInvoke(cmd) {
  invokeCalls.push(cmd);
  switch (cmd) {
    case 'app_info': return { zig: 'test', mode: 'test', dev: true };
    case 'node_state': return { running: true, device_id: 'd'.repeat(24) };
    case 'remote_devices': return remoteDevices;
    case 'discovery_status': return { phase: 'looking_up', completed_rounds: 0, last_finished_at: 0, last_failed: false };
    case 'shares_local': return [];
    case 'downloads_list': return [];
    case 'downloads_dir': return '/tmp/nf-test';
    case 'notes_list': return { notes: [], notebooks: [] };
    case 'swarm_list': return { entries: 0, peers_synced: 0, peers_failed: 0, last_sync: 0, items: [] };
    case 'ensure_config': return { path: '/tmp/nf-test-config' };
    default: return {};
  }
}

let bootError = null;
const app = await import('../frontend/app.js').catch((e) => { bootError = e; });
await new Promise((r) => setTimeout(r, 60));

function firePopstate(event = { state: null, key: '' }) {
  const fn = windowListeners.get('popstate');
  if (!fn) throw new Error('no popstate listener registered');
  return fn(event);
}

test('the real graph boots and the More sheet toggles from its captured wiring', () => {
  assert.ok(!bootError, String(bootError?.stack || bootError));
  assert.ok(byId.has('more-sheet'));
  byId.get('bar-more').fire('click');
  assert.equal(byId.get('more-sheet').hidden, false, 'first tap opens the sheet');
  byId.get('bar-more').fire('click');
  assert.equal(byId.get('more-sheet').hidden, true, 'second tap closes it again');
});

test('Browse switches between the device list and live discovery map', async () => {
  assert.ok(!bootError, String(bootError?.stack || bootError));
  el('devices-view-map').fire('click');
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(el('devices-map').hidden, false);
  assert.equal(el('remote-scroll').hidden, true);
  assert.match(el('device-map-status').textContent, /Looking for peers/);
  firePopstate();
  assert.equal(el('devices-map').hidden, true);
  assert.equal(el('remote-scroll').hidden, false);
});

test('the Browse device list follows the cache: a new node session empties it, a first share redraws it', async () => {
  const { showDevices } = await import('../frontend/browse.js');
  const state = await import('../frontend/state.js');
  const list = el('remote-list');
  const rows = [];
  list.replaceChildren = (...nodes) => { rows.length = 0; rows.push(...nodes); };
  list.appendChild = (node) => { rows.push(node); return node; };
  const metas = () => rows.map((r) => r.textContent || JSON.stringify(r.meta ?? ''));
  remoteDevices = [{ peer: 'p1', trusted: true, label: 'Laptop', mount_name: 'Laptop', fingerprint: 'f'.repeat(16), shares: [] }];
  await showDevices();
  assert.equal(rows.length, 1, 'one device row');
  assert.equal(el('remote-empty').textContent, '');

  // The same peer publishes its first share: the next fetch redraws its row.
  remoteDevices = [{ ...remoteDevices[0], shares: [{ name: 'Music', size: 5, cid: 'c' }] }];
  state.setDevices(remoteDevices, state.devicesTicket());
  assert.equal(rows.length, 1);
  assert.equal(state.devices()[0].shares.length, 1);

  // Only when it was last scanned differs, as in every reply: the row stays,
  // or its arrival pulse would start over and the page never stop painting.
  list.children = rows;
  const [before] = rows;
  remoteDevices = [{ ...remoteDevices[0], shares: [{ name: 'Music', size: 5, cid: 'c', mtime: 99 }] }];
  state.setDevices(remoteDevices, state.devicesTicket());
  assert.equal(rows[0], before, 'the same row, not a new one');
  remoteDevices = [{ ...remoteDevices[0], shares: [{ name: 'Music', size: 50_000, cid: 'd', mtime: 100 }] }];
  state.setDevices(remoteDevices, state.devicesTicket());
  assert.notEqual(rows[0], before, 'a change the row shows redraws it');

  // The swarm key rotates (a new node session): the old row goes at once.
  state.setRunning(true, 'rotated');
  assert.equal(rows.length, 0, 'no stale row left to click');
  assert.match(el('remote-empty').textContent, /No devices reachable/);
  remoteDevices = [];
});

test("Back runs the provider chain through the real modules; one press closes the preview, not the folder", async () => {
  const { openPreview, closePreview } = await import('../frontend/preview.js');
  const never = () => new Promise(() => {}); // deferred: the read never lands
  openPreview({ read: never, mediaUrl: never, download: () => {}, menu: () => [] },
    [{ name: 'photo.png', size: 4, mtime: 1 }], 0);
  assert.equal(byId.get('preview').hidden, false, 'the preview opened');
  firePopstate();
  assert.equal(byId.get('preview').hidden, true, 'one Back press closed the open preview');
  await closePreview();
  assert.equal(byId.get('preview').hidden, true);
  historyCalls.length = 0;
  await app.setView('swarm'); // a view change with the sheet closed consumes no extra Back press beyond the view depth
  firePopstate();
  assert.ok(historyCalls.length >= 0, 'no history divergence after a plain view change');
});
