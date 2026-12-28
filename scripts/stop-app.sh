# Sourced by install-local.sh and bench-devices.sh. install.sh, which runs on
# its own from a pipe, has a copy: keep them the same.

# This user's NomadFS processes: `app`, or the AppImage `runtime`s that serve
# an app its own files. Both are called nomadfs-gui; a runtime's executable is
# the AppImage itself ("AI" and 2 at byte 8).
app_pids() {
  local pid magic kind
  for pid in $(pgrep -u "$(id -u)" -x nomadfs-gui); do
    magic=$(od -An -tx1 -j8 -N3 "/proc/$pid/exe" 2>/dev/null | tr -d ' ') || true
    if [ "$magic" = 414902 ]; then kind=runtime; else kind=app; fi
    if [ "$kind" = "$1" ]; then echo "$pid"; fi
  done
}

# Stops the running app; it unmounts its mount first, on SIGTERM. Its runtime
# ends by itself after it: killed along with it, the app would lose its
# program file while still closing, and crash (SIGBUS).
stop_app() {
  local pids
  pids=$(app_pids app)
  [ -z "$pids" ] || kill $pids 2>/dev/null || true
  for _ in $(seq 50); do [ -n "$(app_pids app)" ] || break; sleep 0.1; done
  pids=$(app_pids app)
  [ -z "$pids" ] || kill -9 $pids 2>/dev/null || true
  for _ in $(seq 30); do [ -n "$(app_pids runtime)" ] || break; sleep 0.1; done
  pids=$(app_pids runtime)
  [ -z "$pids" ] || kill $pids 2>/dev/null || true
}
