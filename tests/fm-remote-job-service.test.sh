#!/usr/bin/env bash
# The remote worker and the fm-remote Herdr server as systemd services on Linux.
#
# Drives the real doctor, job library, and worker in a private account whose
# ~/.local/bin holds a systemctl, loginctl, and sudo that model systemd: they
# keep unit state in files, and a restart runs the real worker, or a process
# that really listens on the Herdr socket. The runner's own systemd, account,
# and Herdr are never reached.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
[ -r /proc/net/unix ] || { echo "skip: these services exist only on Linux"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-remote-job-service)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
JOB=firstmate-remote-job.service
HERDR=firstmate-herdr-fm-remote.service
CASE_N=0

stop_case() {
  local file pid
  for file in "$TMP_ROOT"/case*/systemd/*.pid "$TMP_ROOT"/case*/stray.pid; do
    [ -f "$file" ] || continue
    pid=$(cat "$file")
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -KILL -- "-$pid" 2>/dev/null || true
  done
}
trap 'stop_case; fm_test_cleanup' EXIT

# new_case: an account whose host declares no Firstmate unit and has lingering.
new_case() {
  stop_case
  CASE_N=$((CASE_N + 1))
  C="$TMP_ROOT/case$CASE_N"
  A="$C/home"
  B="$A/.local/bin"
  FAKE="$C/systemd"
  LOG="$C/calls.log"
  UNITS="$A/.config/systemd/user"
  mkdir -p "$B" "$FAKE" "$C/project"
  : > "$LOG"
  printf 'yes\n' > "$FAKE/linger"

  cat > "$B/loginctl" <<'SH'
#!/usr/bin/env bash
cat "$FAKE/linger"
SH
  cat > "$B/sudo" <<'SH'
#!/usr/bin/env bash
[ "$1" = -n ] && [ ! -e "$FAKE/sudo-denied" ] || { echo 'sudo: a password is required' >&2; exit 1; }
shift
printf 'sudo %s\n' "$(basename "$1") ${*:2}" >> "$LOG"
VIA_SUDO=1 exec "$@"
SH
  cat > "$B/systemctl" <<'SH'
#!/usr/bin/env bash
scope=system
if [ "$1" = --user ]; then scope=user; shift; fi
verb=$1
unit=${!#}
state="$FAKE/$scope-$unit"
pid=$(cat "$state.pid" 2>/dev/null)
[ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || pid=
case "$verb" in
  show-environment) exit 0 ;;
  daemon-reload) touch "$FAKE/reloaded"; exit 0 ;;
  show)
    load=not-found enabled='' user=''
    if [ "$scope" = system ] && [ -f "$state.declared" ]; then
      load=loaded enabled=enabled user=$(cat "$state.declared")
    elif [ "$scope" = user ] && [ -f "$HOME/.config/systemd/user/$unit" ]; then
      load=loaded enabled=disabled
      [ ! -f "$state.enabled" ] || enabled=enabled
    fi
    active=inactive result=success
    [ -z "$pid" ] || active=active
    [ ! -f "$state.condition" ] || result=exec-condition
    printf '%s\n' "LoadState=$load" "ActiveState=$active" "Result=$result" "MainPID=${pid:-0}" \
      "User=$user" "UnitFileState=$enabled" NeedDaemonReload=no
    exit 0
    ;;
esac
printf '%s %s %s\n' "$scope" "$verb" "$unit" >> "$LOG"
case "$verb" in
  enable) touch "$state.enabled" ;;
  restart)
    [ "$scope" = user ] || [ -n "${VIA_SUDO:-}" ] || { echo 'Access denied' >&2; exit 1; }
    if [ -n "$pid" ]; then
      kill -TERM "$pid"
      for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
      kill -KILL -- "-$pid" 2>/dev/null
    fi
    rm -f "$state.pid"
    [ ! -f "$state.condition" ] || exit 0
    set -m
    case "$unit" in
      firstmate-remote-job.service) exec env FM_ROOT_OVERRIDE="$TEST_REPO" "$TEST_REPO/bin/fm-remote-job-worker.sh" ;;
      *) exec herdr server --session fm-remote ;;
    esac < /dev/null >> "$FAKE/$unit.log" 2>&1 &
    printf '%s\n' "$!" > "$state.pid"
    ;;
esac
SH
  cat > "$B/herdr" <<'SH'
#!/usr/bin/env python3
import json, os, socket, sys
path = os.path.join(os.environ["FAKE"], "h.sock")
def ask(message):
    c = socket.socket(socket.AF_UNIX); c.connect(path); c.sendall(message); c.recv(9); c.close()
try:
    ask(b"ping"); running = True
except OSError:
    running = False
args = sys.argv[1:]
if args[0] == "status":
    print(json.dumps({"client": {"protocol": 1}, "server": {"running": running, "protocol": 1, "compatible": True, "socket": path}}))
elif args[:2] == ["server", "stop"]:
    ask(b"stop")
elif args[0] == "server":
    if running: sys.exit("error: herdr server is already running")
    if os.path.exists(path): os.unlink(path)
    listener = socket.socket(socket.AF_UNIX); listener.bind(path); listener.listen(9)
    while True:
        c, _ = listener.accept(); message = c.recv(9); c.sendall(b"ok"); c.close()
        if message == b"stop": os.unlink(path); break
SH
  cat > "$B/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  --version:*) printf '0.2.6\n' ;;
  update:--help) printf '%s\n' --archive-body ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv <id> [<id>...]' ;;
esac
SH
  printf '#!/usr/bin/env bash\n' > "$B/treehouse"
  cp "$B/treehouse" "$B/claude"
  chmod +x "$B"/*
  local tool
  for tool in jq git python3 ps sleep; do ln -s "$(command -v "$tool")" "$B/$tool"; done
}

in_account() {
  env -u FM_REMOTE_JOB_STATE_ROOT -u FM_REMOTE_JOB_ACTIVE -u FM_ROOT_OVERRIDE \
    HOME="$A" FM_HOME="$C/project" PATH="$B:$PATH" FAKE="$FAKE" LOG="$LOG" TEST_REPO="$ROOT" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_SYSTEM_BIN_DIRS='' "$@"
}

doctor() { # <expected exit> [--fix]
  local want=$1 rc=0
  shift
  OUT=$(in_account "$ROOT/bin/fm-remote-doctor.sh" "$@" 2>&1) || rc=$?
  expect_code "$want" "$rc" "doctor $*"$'\n'"$OUT"
}

# What every ordinary fm-on command does before it stages its job.
ensure() {
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  in_account bash -c '. "$1/bin/fm-remote-job-lib.sh"
    fm_remote_job_ensure_worker "$1" "$HOME" || { printf "%s\n" "$FM_REMOTE_JOB_ERROR"; exit 1; }' _ "$ROOT" 2>&1
}

declare_system_units() { # <account>
  printf '%s\n' "$1" > "$FAKE/system-$JOB.declared"
  printf '%s\n' "$1" > "$FAKE/system-$HERDR.declared"
}

stray() { # <command...>; starts it as this account, outside any service
  set -m
  in_account "$@" < /dev/null >> "$C/stray.log" 2>&1 &
  printf '%s\n' "$!" > "$C/stray.pid"
  set +m
}

# --- a host that declares the units ------------------------------------------

new_case
declare_system_units "$(id -un)"
doctor 1
assert_contains "$OUT" 'check lingering=skip: this host declares' "declared units still required lingering"
assert_contains "$OUT" "check remote-job-worker-loaded=fixable: the system unit $JOB is not running" "a stopped system unit was not a gap"
[ ! -s "$LOG" ] || fail "a read-only doctor run changed a service: $(cat "$LOG")"
doctor 0 --fix
assert_contains "$OUT" "fix remote-job-worker=applied: installed or reloaded the system unit $JOB" "the worker repair was not reported"
assert_contains "$OUT" "check remote-job-worker-loaded=ok: the system unit $JOB runs the worker" "the worker is not the unit's"
assert_grep "sudo systemctl restart $JOB" "$LOG" "the worker unit was not restarted through sudo -n"
assert_grep "sudo systemctl restart $HERDR" "$LOG" "the Herdr unit was not restarted through sudo -n"
assert_no_grep '^user ' "$LOG" "user units were touched on a host that declares system units"
assert_absent "$UNITS" "user units were written on a host that declares system units"
: > "$LOG"
doctor 0 --fix
[ ! -s "$LOG" ] || fail "--fix restarted healthy services: $(cat "$LOG")"
pass "declared system units are restarted through sudo and left alone once healthy"

kill -KILL -- "-$(cat "$FAKE/system-$JOB.pid")"
rm -f "$A/.firstmate/remote-job/worker.ready"
ensure > /dev/null || fail "an ordinary command could not restart the worker's unit"
assert_grep "sudo systemctl restart $JOB" "$LOG" "an ordinary command started the worker some other way"
pass "an ordinary command brings a dead worker back through its unit"

new_case
declare_system_units "$(id -un)"
touch "$FAKE/sudo-denied"
doctor 1 --fix
assert_contains "$OUT" "fix remote-job-worker=failed: could not restart the system unit $JOB: sudo: a password is required" "a refused sudo was not reported"
rm -f "$FAKE/sudo-denied"
touch "$FAKE/system-$JOB.condition"
SECONDS=0
out=$(ensure) && fail "a unit whose start condition said no was reported ready"
assert_contains "$out" 'did not start: it is inactive (result: exec-condition)' "the skipped unit was not named"
[ "$SECONDS" -lt 15 ] || fail "a skipped unit was waited for ${SECONDS}s"
pass "a refused sudo and a skipped unit are reported at once, with no fallback"

# --- a host that does not ----------------------------------------------------

new_case
declare_system_units somebody-else
printf 'no\n' > "$FAKE/linger"
doctor 1 --fix
assert_contains "$OUT" 'check lingering=human: lingering is off' "missing lingering was not a human gap"
assert_contains "$OUT" "action: lingering: run 'sudo loginctl enable-linger $(id -un)'" "the lingering gap named no step"
out=$(ensure) && fail "a worker was started without lingering"
assert_contains "$out" 'enable-linger' "an ordinary command did not name the lingering gap"
[ ! -s "$LOG" ] || fail "a service was changed without lingering: $(cat "$LOG")"
assert_absent "$A/.firstmate/remote-job/worker.pid" "a worker runs without a service"
pass "without lingering nothing is started, and the step to take is named"

printf 'yes\n' > "$FAKE/linger"
doctor 0 --fix
assert_contains "$OUT" "check remote-job-worker=ok: the user unit $JOB matches" "the worker unit was not confirmed"
assert_contains "$OUT" "check herdr-service=ok: the user unit $HERDR matches" "the Herdr unit was not confirmed"
assert_grep "user enable $JOB" "$LOG" "the worker unit was not enabled for boot"
assert_grep "user enable $HERDR" "$LOG" "the Herdr unit was not enabled for boot"
assert_no_grep sudo "$LOG" "user units went through sudo"
if command -v systemd-analyze >/dev/null 2>&1; then
  verify=$(systemd-analyze --user verify "$UNITS/$JOB" "$UNITS/$HERDR" 2>&1 | grep -F "$UNITS" || true)
  [ -z "$verify" ] || fail "systemd rejects a written unit: $verify"
fi
: > "$LOG"
doctor 0 --fix
[ ! -s "$LOG" ] || fail "--fix restarted healthy user units: $(cat "$LOG")"
printf '# edited\n' >> "$UNITS/$JOB"
doctor 1
assert_contains "$OUT" 'check remote-job-worker=fixable:' "an edited unit was accepted"
doctor 0 --fix
assert_no_grep '# edited' "$UNITS/$JOB" "the edited unit was not rewritten"
pass "with lingering the units are written, enabled, started, and repaired"

# --- processes started outside the services ----------------------------------

new_case
stray bash -c "'$ROOT/bin/fm-remote-job-worker.sh' & exec herdr server --session fm-remote"
for _ in $(seq 1 200); do
  [ -f "$A/.firstmate/remote-job/worker.ready" ] && [ -S "$FAKE/h.sock" ] && break
  sleep 0.05
done
ensure > /dev/null || fail "an ordinary command refused a healthy worker"
[ ! -s "$LOG" ] || fail "an ordinary command replaced a healthy worker: $(cat "$LOG")"
doctor 1
assert_contains "$OUT" "runs outside $JOB" "a worker outside its service passed"
assert_contains "$OUT" "check herdr-server=fixable: session fm-remote runs outside $HERDR" "a server outside its service passed"
doctor 0 --fix
assert_contains "$OUT" "check remote-job-worker-loaded=ok: the user unit $JOB runs the worker" "the worker was not moved into its service"
pass "a worker and a server started outside their services are moved into them"

# --- a host without /bin/ps or /bin/sleep ------------------------------------

# shellcheck disable=SC2016 # Expanded by the inner shell.
out=$(in_account bash -c '. "$1/bin/fm-remote-job-lib.sh"
  fm_remote_job_stage "$HOME" "$1" "$2" fm-remote-doctor.sh --worker-tool-probe < /dev/null > /dev/null || { echo "$FM_REMOTE_JOB_ERROR"; exit 1; }
  fm_remote_job_wait "$HOME" "$FM_REMOTE_JOB_ID" || { echo "$FM_REMOTE_JOB_ERROR"; exit 1; }
  printf "%s %s %s\n" "$FM_REMOTE_JOB_PS" "$FM_REMOTE_JOB_SLEEP" "$FM_REMOTE_JOB_EXIT"' _ "$ROOT" "$C/project") \
  || fail "a job failed without the fixed ps and sleep paths: $out"
[ "$out" = "$B/ps $B/sleep 0" ] || fail "ps and sleep did not come from the operator PATH: $out"
pass "jobs are staged and run with ps and sleep from the operator PATH"
