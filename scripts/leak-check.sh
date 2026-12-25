#!/usr/bin/env bash
# Real nodes do real work, stop, and must have freed everything.
#   zig build leak-check          builds the program and runs this
#   scripts/leak-check.sh <bin>   the program of src/leak_check.zig
#
# steady: one node writes, reads and deletes the same file over and over; the
#         number of live allocations must not grow with the rounds.
# pair:   two trusted nodes; files written on one over WebDAV are read, moved
#         and deleted on the other, through FUSE where there is one.
#
# The nodes have their own homes and a random swarm key, and don't announce
# themselves: they never meet the ones this machine really runs.
set -uo pipefail
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
dir=$(mktemp -d "${TMPDIR:-/tmp}/nomadfs-leak-check.XXXXXX") || exit 1
key=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
base=$((20000 + RANDOM % 10000))

cleanup() {
  local f
  for f in "${dir:?}"/*/pid; do [ -s "$f" ] && kill -9 "$(cat "$f")" 2>/dev/null; done
  if [ -d "${dir:?}/mnt" ] && command -v fusermount3 >/dev/null; then fusermount3 -uz "${dir:?}/mnt" 2>/dev/null; fi
  rm -rf "${dir:?}"
}
trap cleanup EXIT

fail() { echo "leak-check: $1"; return 1; }

# config <node> <port> [peer port]
config() {
  mkdir -p "$dir/$1"
  cat > "$dir/$1/node.conf" <<CONF
nickname = "leak$1"
swarm_key = "$key"
port = $2
storage_path = "$dir/$1/data"
enable_mdns = false
${3:+bootstrap_peers = ["tcp://127.0.0.1:$3"]}
CONF
}

# once <node> <args...>: a command that ends by itself
once() { local n=$1; shift; HOME="$dir/$n" "$bin" "$@" "$dir/$n/node.conf"; }

# start <node> <args...>: runs it in the background, its output in <node>/log
start() {
  local n=$1; shift
  HOME="$dir/$n" "$bin" "$@" "$dir/$n/node.conf" > "$dir/$n/log" 2>&1 &
  echo $! > "$dir/$n/pid"
}

# url <node>: its WebDAV address, once it serves
url() {
  local u
  for _ in $(seq 60); do
    u=$(grep -ao 'http://127.0.0.1:[0-9]*/[0-9a-f]*' "$dir/$1/log" | head -1)
    [ -n "$u" ] && { echo "$u"; return; }
    sleep 0.5
  done
  return 1
}

live() { grep -a '^leak-check: [0-9]* live' "$dir/$1/log" | tail -1 | tr -dc 0-9; }

# finish <node>: stops it and checks what it says about leaks
finish() {
  local pid code=0
  pid=$(cat "$dir/$1/pid")
  kill -INT "$pid" 2>/dev/null
  for _ in $(seq 60); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$pid" 2>/dev/null; then fail "$1 didn't stop in 30 s"; return 1; fi
  wait "$pid" || code=$?
  : > "$dir/$1/pid"
  # " leaked: " is std's, for what the program's start code allocated.
  if [ $code = 0 ] && grep -aq '^leak-check: 0 allocations leaked' "$dir/$1/log" && ! grep -aq ' leaked: ' "$dir/$1/log"; then
    echo "leak-check: $1: nothing leaked"
    return 0
  fi
  grep -av '^leak-check: [0-9]* live' "$dir/$1/log" | tail -150
  fail "$1: exit code $code, see above"
}

put() { [ "$(curl -s -m 30 -o /dev/null -w '%{http_code}' -T "$1" "$2")" = 201 ]; }

# rounds <url> <count>
rounds() {
  for _ in $(seq "$2"); do
    put "$dir/file" "$1/Swarm/same.bin" || { fail "steady: a write failed"; return 1; }
    curl -s -m 30 "$1/Swarm/same.bin" | cmp -s - "$dir/file" || { fail "steady: read something else"; return 1; }
    curl -s -m 30 -o /dev/null -X PROPFIND -H 'Depth: 1' "$1/Swarm/"
    curl -sf -m 30 -o /dev/null -X DELETE "$1/Swarm/same.bin" || { fail "steady: a delete failed"; return 1; }
  done
}

steady() {
  local u before after bad=0
  config steady "$base"
  start steady --webdav $((base + 1))
  u=$(url steady) || { cat "$dir/steady/log"; fail "steady: no WebDAV"; return 1; }
  rounds "$u" 100 || return 1
  sleep 4; before=$(live steady)
  rounds "$u" 500 || return 1
  sleep 4; after=$(live steady)
  echo "leak-check: steady: $before live after 100 rounds, $after after 600"
  # One allocation kept per round would be 500 more.
  [ $((after - before)) -lt 100 ] || { fail "steady: live allocations grow with the rounds"; bad=1; }
  finish steady || bad=1
  return $bad
}

# trust <node> <other>
trust() {
  local ticket
  ticket=$(once "$2" --pair 2>/dev/null | grep -ao 'nomadfs://pair[^ ]*' | head -1)
  once "$1" --trust "$ticket" > "$dir/$1/trust" 2>&1 || { cat "$dir/$1/trust"; fail "pair: --trust failed"; }
}

pair() {
  local a=$((base + 10)) b=$((base + 11)) u there i bad=0 fuse=0
  config a $a $b
  config b $b $a
  trust a b || return 1
  trust b a || return 1
  start a --webdav $((base + 12))
  u=$(url a) || { cat "$dir/a/log"; fail "pair: no WebDAV"; return 1; }
  if [ -w /dev/fuse ] && command -v fusermount3 >/dev/null; then
    fuse=1
    mkdir "$dir/mnt"
    there="$dir/mnt/Swarm"
    start b --mount "$dir/mnt"
  else
    echo "leak-check: pair: no FUSE here, both nodes use WebDAV"
    start b --webdav $((base + 13))
    there=$(url b)/Swarm || { fail "pair: no WebDAV on b"; return 1; }
  fi
  # A write needs the other device's copy: it fails until the two connect.
  for _ in $(seq 60); do put "$dir/file" "$u/Swarm/first.bin" && break; sleep 0.5; done
  for i in $(seq 40); do put "$dir/file" "$u/Swarm/f$i.bin" || { fail "pair: write $i failed"; return 1; }; done
  if [ $fuse = 1 ]; then
    for _ in $(seq 60); do [ -e "$there/f40.bin" ] && break; sleep 0.5; done
    for i in $(seq 40); do cmp "$there/f$i.bin" "$dir/file" || { fail "pair: b read something else"; bad=1; break; }; done
    { mkdir "$there/sub" && cp "$dir/file" "$there/sub/x.bin" && mv "$there/sub/x.bin" "$there/y.bin" &&
      cmp "$there/y.bin" "$dir/file" && unlink "$there/y.bin" && rmdir "$there/sub"; } || { fail "pair: b's changes failed"; bad=1; }
  else
    for _ in $(seq 60); do curl -sf -o /dev/null "$there/f40.bin" && break; sleep 0.5; done
    for i in $(seq 40); do curl -sf "$there/f$i.bin" | cmp - "$dir/file" || { fail "pair: b read something else"; bad=1; break; }; done
  fi
  for i in $(seq 20); do curl -sf -o /dev/null -X DELETE "$u/Swarm/f$i.bin" || { fail "pair: delete $i failed"; bad=1; }; done
  sleep 2
  finish b || bad=1
  finish a || bad=1
  return $bad
}

head -c 700000 /dev/urandom > "$dir/file"
steady & s=$!
pair & p=$!
bad=0
wait $s || bad=1
wait $p || bad=1
[ $bad = 0 ] && echo "leak-check: ok"
exit $bad
