#!/usr/bin/env bash
# A swarm of real nodes in Docker: how long do they take to find each other,
# and how long does one that was away take to be back in touch?
#   zig build swarm-sim               builds the program and runs this
#   scripts/swarm-sim.sh <bin>        any static Linux nomadfs (an older one,
#                                     to compare: SIM_REPORT_ONLY=1)
#
# Two networks that can't reach each other ("home" and "away": packets to the
# other one are dropped, as behind a NAT), and a relay on both:
#
#   home: probe, live x HOME_LIVE, gone x GONE, frozen, seed    away: AWAY nodes
#                              \________ relay ________/
#
# discover:  every node starts knowing only its bootstrap peers (seed and
#            relay); the probe must be connected to all of home, and reach
#            all of away through the relay.
# reconnect: the probe stops. The seed, its first bootstrap peer, and the
#            gone nodes are stopped, the frozen one is paused (its kernel
#            still accepts connections, nothing answers). The probe starts
#            again: same goal, for the nodes that are left.
#
# new network: the probe loses its address and gets another, as a phone that
#            changes Wi-Fi; its old connections look open but are dead.
# late relay: the same again, but the relay answers only a second after the
#            probe started: away must not be given up on meanwhile.
#
# Everything carries a label of this run and is removed at the end; no port
# is published, and the nodes use a random swarm key.
set -uo pipefail
HOME_LIVE=${HOME_LIVE:-4} GONE=${GONE:-5} AWAY=${AWAY:-2}
# Limits in ms, with room for a busy machine.
SWITCH_MS=${SWITCH_MS:-6000}
DISCOVER_MS=${DISCOVER_MS:-10000} HOME_MS=${HOME_MS:-3000} AWAY_MS=${AWAY_MS:-6000}
image=${SIM_IMAGE:-debian:stable-slim}
port=7865 # 1EB9 in node.sh

bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
dir=$(mktemp -d "${TMPDIR:-/tmp}/nomadfs-swarm-sim.XXXXXX") || exit 1
run=nomadfs-sim-$$-$RANDOM
key=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')

cleanup() {
  local ids
  ids=$(docker ps -aq --filter "label=$run")
  # shellcheck disable=SC2086 # one word per container
  [ -n "$ids" ] && docker rm -f $ids >/dev/null 2>&1
  docker network rm "$run-home" "$run-away" >/dev/null 2>&1
  rm -rf "${dir:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

die() { echo "swarm-sim: $1" >&2; exit 1; }
docker info >/dev/null 2>&1 || die "needs a running Docker"
docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null || die "no image $image"

# In the container: runs the node, and says whenever the set of addresses it
# has a connection with changes ("SIM <ms since start> <ip>@<own ip's end>...").
cat > "$dir/node.sh" <<'NODE'
t0=$(date +%s%3N)
echo "SIM start"
/nomadfs /conf/"$1".conf 2>&1 &
trap 'kill -TERM $!; wait $!; exit' TERM INT
last=
while kill -0 $! 2>/dev/null; do
  now=
  while read -r _ local remote state _; do
    [ "$state" = 01 ] || continue
    case "$local $remote" in *:1EB9*) ;; *) continue ;; esac
    h=${remote%:*}
    now="$now $((16#${h:6:2})).$((16#${h:4:2})).$((16#${h:2:2})).$((16#${h:0:2}))@$((16#${local:0:2}))"
  done < /proc/net/tcp
  now=$(printf '%s\n' $now | sort -u | tr '\n' ' ')
  [ "$now" = "$last" ] || echo "SIM $(($(date +%s%3N) - t0)) $now"
  last=$now
  sleep 0.05
done
NODE

# node <name> <network>
node() {
  cat > "$dir/$1.conf" <<CONF
nickname = "$1"
swarm_key = "$key"
port = $port
storage_path = "/tmp/data"
enable_mdns = false
upnp_enabled = false
bootstrap_peers = [$bootstrap]
CONF
  docker create --name "$run-$1" --label "$run" --network "$run-$2" --ip "$(ip "$1" "$2")" --init -e HOME=/tmp -w /tmp \
    -v "$bin:/nomadfs:ro" -v "$dir:/conf:ro" --entrypoint bash "$image" /conf/node.sh "$1" >/dev/null || die "couldn't create $1"
}


# ip <name> <network>: each node keeps its address for good. Left to Docker,
# a stopped node's would go to the next one started.
ip() {
  local i=2 n
  for n in relay seed probe frozen "${live[@]}" "${gone[@]}" "${away[@]}"; do
    [ "$n" = "$1" ] && { echo "10.$net.$([ "$2" = home ] && echo 1 || echo 2).$i"; return; }
    i=$((i + 1))
  done
}

start() { docker start "${@/#/$run-}" >/dev/null || die "couldn't start $*"; }
stop() { docker stop -t 3 "${@/#/$run-}" >/dev/null; }
names() { local i; for i in $(seq "$2"); do echo "$1$i"; done; }

# The probe's log since its last start.
probe_log() { docker logs "$run-probe" 2>&1 | tac | sed '/^SIM start$/q' | tac; }

# direct_ms <ip>...: when the probe first had connections with all of them
# (TCP ones: only nodes that run are asked for, and those authenticate)
direct_ms() {
  probe_log | awk -v want="$*" -v at="$at" '
    BEGIN { n = split(want, w, " "); for (i = 1; i <= n; i++) w[i] = w[i] "@" at }
    $1 == "SIM" && $2 != "start" {
      split("", have); for (i = 3; i <= NF; i++) have[$i] = 1
      for (i = 1; i <= n; i++) if (!(w[i] in have)) next
      print $2; exit
    }'
}

# node_id <name>: the start of its ID, as the log lines have it
node_id() { docker logs "$run-$1" 2>&1 | sed -nE 's/.*Local ID: ([0-9a-f]{8}).*/\1/p' | tail -1; }

# relayed: how many of away's devices the probe has reached through the relay
relayed() {
  probe_log | sed -nE 's/.*relay: reached ([0-9a-f]+) through.*/\1/p; s/.*relay: ([0-9a-f]+) connected through.*/\1/p' | sort -u | grep -cxE "$away_ids"
}

# measure <limit ms> <ms since the probe started> <ip>...: waits for all of them and for all of away.
# Sets home_ms, away_ms and home_at, home_ms by this machine's clock ("" when it took longer).
measure() {
  local limit=$1 t0=$(($(date +%s%3N) - $2)); shift 2
  home_ms='' away_ms=''
  while [ $(($(date +%s%3N) - t0)) -lt "$limit" ]; do
    [ -n "$home_ms" ] || { home_ms=$(direct_ms "$@"); home_at=$(($(date +%s%3N) - t0)); }
    [ -n "$away_ms" ] || { [ "$(relayed)" -ge "$AWAY" ] && away_ms=$(($(date +%s%3N) - t0)); }
    [ -n "$home_ms" ] && [ -n "$away_ms" ] && return
    sleep 0.1
  done
}

bad=0
# report <what> <ms or ""> <limit>
report() {
  if [ -n "$2" ] && [ "$2" -le "$3" ]; then echo "swarm-sim: $1: $2 ms (limit $3)"; return; fi
  echo "swarm-sim: $1: ${2:-not in time}${2:+ ms} (limit $3)  <-- too slow"
  bad=1
}

networks() {
  docker network create --label "$run" --subnet "10.$net.1.0/24" "$run-home" >/dev/null 2>&1 || return 1
  docker network create --label "$run" --subnet "10.$net.2.0/24" "$run-away" >/dev/null 2>&1 && return
  docker network rm "$run-home" >/dev/null
  return 1
}
# Docker refuses a subnet another of its networks has: try some others.
for _ in $(seq 20); do net=$((100 + RANDOM % 150)); networks && break; net=; done
[ -n "$net" ] || die "couldn't create the networks"
mapfile -t live < <(names live "$HOME_LIVE")
mapfile -t gone < <(names gone "$GONE")
mapfile -t away < <(names away "$AWAY")

# The anchors first: the others' bootstrap lists need their addresses.
bootstrap=
node seed home
node relay home
docker network connect --ip "$(ip relay away)" "$run-away" "$run-relay" || die "couldn't put the relay on both networks"
start seed relay
seed_ip=$(ip seed home) relay_home=$(ip relay home)
bootstrap="\"tcp://$seed_ip:$port\", \"tcp://$relay_home:$port\""
for n in probe frozen "${live[@]}" "${gone[@]}"; do node "$n" home; done
bootstrap="\"tcp://$(ip relay away):$port\""
for n in "${away[@]}"; do node "$n" away; done

echo "swarm-sim: $((HOME_LIVE + GONE + AWAY + 4)) nodes, $(basename "$bin")"
start frozen "${live[@]}" "${gone[@]}" "${away[@]}" probe
live_ips=("$relay_home"); for n in "${live[@]}"; do live_ips+=("$(ip "$n" home)"); done
at=$(ip probe home) at=${at##*.}
gone_ips=("$seed_ip" "$(ip frozen home)"); for n in "${gone[@]}"; do gone_ips+=("$(ip "$n" home)"); done
away_ids=
for n in "${away[@]}"; do
  for _ in $(seq 50); do id=$(node_id "$n"); [ -n "$id" ] && break; sleep 0.1; done
  [ -n "$id" ] || die "$n didn't start"
  away_ids="$away_ids${away_ids:+|}$id"
done
measure "$DISCOVER_MS" 0 "${live_ips[@]}" "${gone_ips[@]}"
report "discover: home" "$home_ms" "$DISCOVER_MS"
report "discover: away, through the relay" "$away_ms" "$DISCOVER_MS"

# It has to have written down whom it met before it goes.
known=0
for _ in $(seq 400); do
  known=$(docker exec "$run-probe" bash -c 'cat $(find /tmp -name known_peers) 2>/dev/null | wc -l')
  [ "$known" -ge $((HOME_LIVE + GONE + AWAY + 3)) ] && break
  sleep 0.1
done
echo "swarm-sim: the probe remembers $known devices"
[ -n "${SIM_LOG:-}" ] && probe_log > "$SIM_LOG.discover"

stop probe
stop seed "${gone[@]}"
docker pause "$run-frozen" >/dev/null
start probe
measure "${WAIT_MS:-20000}" 0 "${live_ips[@]}"
report "reconnect: home" "$home_ms" "$HOME_MS"
report "reconnect: away, through the relay" "$away_ms" "$AWAY_MS"
[ -n "${SIM_LOG:-}" ] && probe_log > "$SIM_LOG.reconnect"

# In its steady state: the round it started with is over.
sleep 9
docker network disconnect "$run-home" "$run-probe"
at=200
docker exec "$run-probe" bash -c 'echo "SIM start" > /proc/1/fd/1'
docker network connect --ip "10.$net.1.200" "$run-home" "$run-probe"
measure "${WAIT_MS:-20000}" 0 "${live_ips[@]}"
# Its clock started with the container: this machine's says how long it took.
[ -n "$home_ms" ] && home_ms=$home_at
report "new network: home" "$home_ms" "$SWITCH_MS"
report "new network: away, through the relay" "$away_ms" "$SWITCH_MS"
[ -n "${SIM_LOG:-}" ] && probe_log > "$SIM_LOG.switch"

stop probe
docker pause "$run-relay" >/dev/null
started=$(date +%s%3N)
start probe
sleep 1
docker unpause "$run-relay" >/dev/null
measure "${WAIT_MS:-20000}" $(($(date +%s%3N) - started)) "${live_ips[@]}"
report "late relay: home" "$home_ms" "$HOME_MS"
report "late relay: away" "$away_ms" "$AWAY_MS"

if [ $bad = 1 ] || [ -n "${SIM_LOG:-}" ]; then
  log=${SIM_LOG:-$(mktemp "${TMPDIR:-/tmp}/nomadfs-swarm-sim-log.XXXXXX")}
  probe_log > "$log"
  echo "swarm-sim: the probe's log: $log"
fi
[ -n "${SIM_REPORT_ONLY:-}" ] && exit 0
[ $bad = 0 ] && echo "swarm-sim: ok"
exit $bad
