# Chapter 11: Testing

NomadFS is tested with Zig's built-in test runner at three levels: unit tests
next to the code, an in-process integration suite under `tests/`, and
separate harnesses for the mobile bindings.

## 1. Build Steps (`build.zig`)

| Command | Runs |
| :--- | :--- |
| `zig build test` | All three below, **in sequence**: module → executable → integration |
| `zig build test-mod` | `test` blocks reachable from `src/root.zig` (the `nomadfs` module) |
| `zig build test-exe` | `test` blocks reachable from `src/main.zig` |
| `zig build test-int` | `tests/runner.zig` (integration suite) |
| `zig build leak-check` | Real nodes on a heap that lists leaks (not part of `test`; about a minute) |
| `zig build swarm-sim` | 15 real nodes on Docker networks, timed (not part of `test`; under a minute) |

The steps are chained on purpose (`run_exe_tests` depends on
`run_mod_tests`, integration on both): several tests bind real TCP ports on
localhost and would collide if run in parallel.

**There is no test filter.** `build.zig` doesn't pass `b.args` to the test
artifacts or set `filters`, so `zig build test -- --test-filter "dht"` runs
everything. To narrow a run, use the step that covers the code
(`test-int`, `test-mod`), or run one file directly, e.g.
`zig test src/storage/chunker.zig` for a self-contained file.

## 2. Unit Tests (`src/`)

Every source file carries its own `test` blocks, and `src/root.zig` imports
every module in a final `test { … }` block so none is skipped (including
modules nothing else imports yet, such as `cluster/vectors.zig` and
`metrics.zig`). Examples of what they pin down:

- `storage/chunker.zig`: chunks reassemble to the input and cut points don't
  depend on how the reader hands over the bytes;
- `storage/dag/codec.zig`: malformed, truncated or unsorted blocks are
  rejected;
- `fs/tree.zig`: scan a folder, list it, read ranges across leaf boundaries,
  rescans reproduce the same root;
- `fs/manifest.zig`: concurrent edits keep both identically on both sides,
  an edit beats a concurrent delete, conflict names, unsafe peer paths;
- `device/*`: ticket canonical form and signatures, trust-store signing,
  hello binding, rotation acceptance rules;
- `net/transport/noise.zig`: key files are `0600` and never overwritten.

Tests use `std.testing.allocator`, which fails a test on any leak.

### Leaks in a whole node

`zig build leak-check` builds the CLI node with `src/leak_check.zig` as its
root, whose heap (`src/heap.zig`, zigward's `track_leaks`) remembers where each
allocation was made, and runs `scripts/leak-check.sh` with it on Linux or macOS:

- **steady**: one node writes, reads and deletes the same file 600 times over
  WebDAV. The live allocations must not grow between round 100 and round 600,
  which finds memory that piles up but is freed on exit.
- **pair**: two trusted nodes share files; one writes over WebDAV, the other
  reads, moves and deletes through FUSE.

Each node then stops and must have freed everything; otherwise the step fails
and prints the stack of every place that leaked. Memory from C code (stb) and
commands that end with `std.process.exit` aren't covered.

Tracking is slow, so nothing that ships has it: only that root file turns it
on, the program is never installed, and there is no build option for it.

### How fast a swarm finds itself

`zig build swarm-sim` runs `scripts/swarm-sim.sh` with the CLI node: two Docker
networks that drop each other's packets, one node (the relay) on both, and a
probe whose connections are timed.

- **discover**: every node knows only its bootstrap peers. The probe must be
  connected to its whole network, and reach the other one through the relay.
- **reconnect**: the probe stops; its first bootstrap peer and five devices are
  stopped and one is frozen (it accepts connections and says nothing). The
  probe starts again and must be back with the devices that are left.
- **new network**: the probe loses its address and gets another one, like a phone
  that changes Wi-Fi.
- **late relay**: the same, with a relay that answers a second late.

The step fails past the limits at the top of the script (`HOME_MS`, `AWAY_MS`,
`DISCOVER_MS`, and `HOME_LIVE`, `GONE`, `AWAY` for the size). To compare with
another build: `SIM_REPORT_ONLY=1 scripts/swarm-sim.sh <nomadfs>`.

## 3. Integration Suite (`tests/`)

`tests/runner.zig` imports every suite; `tests/helpers.zig` provides
`TestPeer` (an in-process node on a given port). The nodes run in one
process and talk over real loopback TCP with the full Noise + Yamux stack.

| Directory | Files | Covers |
| :--- | :--- | :--- |
| `tests/network/` | `integration`, `security`, `manager`, `mdns`, `yamux`, `yamux_flow_control` | TCP loopback, handshake failures (wrong swarm key, dropped or silent peers), identity binding and transport-key pinning, connection manager, LAN announcements, Yamux streams and windows |
| `tests/dht/` | `lookup`, `rpc`, `ping`, `store`, `discovery`, `churn`, `kbucket_standard`, `auth` | RPC encoding, PING identity checks, iterative lookups (5-node discovery and churn), k-bucket rules, device auth over the wire |
| `tests/cluster/` | `transfer`, `revocation`, `share`, `swarm`, `rotation`, `swarm_backup` | put/get across nodes, revocation propagation, browsing shares, swarm folder sync and conflicts, key rotation, backup devices |

`tests/network/memory_stream.zig` is an in-memory `Stream` used for
deterministic Noise/Yamux tests without sockets. `tests/dht/ping_test_main.zig`
is not imported by the runner.

## 4. Mobile Bindings

These are run by hand, outside `zig build test`
([Chapter 10](./mobile/api.md)):

- `cd src/mobile && swift test`: a two-node put/get round trip through the
  Swift package and the real library;
- `src/mobile/android/emulator/harness.sh`: builds a debug APK, installs it
  on an emulator or phone, and runs a two-node transfer through the Java
  binding;
- `src/mobile/testing/host-probe.c`: a desktop C client for cross-device
  transfers.

## 5. What Is Not There

- **CI**: the only GitHub workflow (`.github/workflows/site.yml`) builds and
  deploys the website. Tests are run locally.
- **Docker end-to-end tests**: none. The `Dockerfile` only packages the
  binary, and still pins Zig 0.15.2 ([Chapter 8.1](./ops/deployment.md)).
- **Fuzzing**: not set up. The parsers that take network input
  (`codec.decode`, `rpc.Message.deserialize`, manifest JSON, tickets) are the
  natural first targets.
- **FUSE**: the mount has no integration test; it is exercised by hand.

---

[Back to the Internals Book](./README.md)
