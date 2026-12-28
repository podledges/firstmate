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
MY_JOB="firstmate-remote-job-$(id -un).service"
MY_HERDR="firstmate-herdr-fm-remote-$(id -un).service"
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
cat "${0%/home/.local/bin/*}/systemd/linger"
SH
  cat > "$B/sudo" <<'SH'
#!/usr/bin/env bash
C=${0%/home/.local/bin/*} FAKE=${0%/home/.local/bin/*}/systemd LOG=${0%/home/.local/bin/*}/calls.log
[ "$1" = -n ] && [ ! -e "$FAKE/sudo-denied" ] || { echo 'sudo: a password is required' >&2; exit 1; }
shift
printf 'sudo %s\n' "$(basename "$1") ${*:2}" >> "$LOG"
VIA_SUDO=1 exec "$@"
SH
  cat > "$B/systemctl" <<'SH'
#!/usr/bin/env bash
FAKE=${0%/home/.local/bin/*}/systemd LOG=${0%/home/.local/bin/*}/calls.log
scope=system
if [ "$1" = --user ]; then scope=user; shift; fi
[ "$scope" = system ] || [ ! -e "$FAKE/no-user-manager" ] || exit 1
verb=$1
unit=${!#}
state="$FAKE/$scope-$unit"
pid=$(cat "$state.pid" 2>/dev/null)
[ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || pid=
case "$verb" in
  show-environment) exit 0 ;;
  daemon-reload) touch "$FAKE/reloaded"; exit 0 ;;
  show)
    load=not-found enabled='' user='' wanted=''
    if [ "$scope" = system ] && [ -f "$state.declared" ]; then
      load=loaded enabled=enabled user=$(cat "$state.declared")
      for pulled in static linked; do
        [ ! -f "$state.$pulled" ] || { enabled=$pulled wanted=$(cat "$state.$pulled"); }
      done
      [ ! -f "$state.masked" ] || load=masked user='' enabled=masked
    elif [ "$scope" = user ] && [ -f "$HOME/.config/systemd/user/$unit" ]; then
      load=loaded enabled=disabled
      [ ! -f "$state.enabled" ] || enabled=enabled
    fi
    active=inactive result=success
    [ -z "$pid" ] || active=active
    [ ! -f "$state.condition" ] || result=exec-condition
    printf '%s\n' "LoadState=$load" "ActiveState=$active" "Result=$result" "MainPID=${pid:-0}" \
      "User=$user" "UnitFileState=$enabled" NeedDaemonReload=no "WantedBy=$wanted" RequiredBy=
    exit 0
    ;;
esac
printf '%s %s %s\n' "$scope" "$verb" "$unit" >> "$LOG"
wants="$HOME/.config/systemd/user/default.target.wants"
stop_unit() {
  if [ -n "$pid" ]; then
    kill -TERM "$pid"
    for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    kill -KILL -- "-$pid" 2>/dev/null
  fi
  rm -f "$state.pid"
}
case "$verb" in
  enable) touch "$state.enabled"; mkdir -p "$wants"; ln -sf "../$unit" "$wants/$unit" ;;
  stop) stop_unit ;;
  disable)
    [ -e "$HOME/.config/systemd/user/$unit" ] || { echo "Failed to disable unit: Unit $unit does not exist" >&2; exit 1; }
    case " $* " in *' --now '*) stop_unit ;; esac
    rm -f "$state.enabled" "$wants/$unit"
    ;;
  start|restart)
    [ "$scope" = user ] || [ -n "${VIA_SUDO:-}" ] || { echo 'Access denied' >&2; exit 1; }
    [ "$verb" = restart ] || [ -z "$pid" ] || exit 0
    stop_unit
    [ ! -f "$state.condition" ] || exit 0
    set -m
    case "$unit" in
      firstmate-remote-job*.service) program=(env FM_ROOT_OVERRIDE="$TEST_REPO" "$TEST_REPO/bin/fm-remote-job-worker.sh") ;;
      *) program=(herdr server --session fm-remote) ;;
    esac
    [ ! -L "${FAKE%/systemd}/ln" ] || export FAKE_SOCKET_DIR="${FAKE%/systemd}/ln"
    [ ! -f "$state.wrapped" ] || program=(bash -c '"$@"; exit' _ "${program[@]}")
    "${program[@]}" < /dev/null >> "$FAKE/$unit.log" 2>&1 &
    printf '%s\n' "$!" > "$state.pid"
    ;;
esac
SH
  cat > "$B/herdr" <<'SH'
#!/usr/bin/env python3
import json, os, socket, sys
fake = os.path.abspath(__file__).rsplit("/home/.local/bin/", 1)[0] + "/systemd"
path = os.environ.get("FAKE_SOCKET_DIR", fake) + "/h.sock"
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
    with open(fake + "/servers", "a") as servers: servers.write("%d\n" % os.getpid())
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

declare_account_units() { # <account>; under the names that carry this account
  printf '%s\n' "$1" > "$FAKE/system-$MY_JOB.declared"
  printf '%s\n' "$1" > "$FAKE/system-$MY_HERDR.declared"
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
! grep -q '^user ' "$LOG" || fail "user units were touched on a host that declares system units: $(cat "$LOG")"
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

new_case
declare_system_units "$(id -un)"
touch "$FAKE/system-$JOB.wrapped" "$FAKE/system-$HERDR.wrapped"
doctor 0 --fix
assert_contains "$OUT" "check remote-job-worker-loaded=ok: the system unit $JOB runs the worker" "a wrapped worker was not the unit's"
assert_contains "$OUT" 'check herdr-server=ok:' "a wrapped Herdr server was not the unit's"
worker=$(cat "$A/.firstmate/remote-job/worker.pid")
server=$(cat "$FAKE/servers")
[ "$server" != "$(cat "$FAKE/system-$HERDR.pid")" ] || fail "the Herdr stand-in was not wrapped"
: > "$LOG"
doctor 0 --fix
[ ! -s "$LOG" ] || fail "--fix restarted healthy wrapped services: $(cat "$LOG")"
[ "$(cat "$A/.firstmate/remote-job/worker.pid")" = "$worker" ] || fail "--fix replaced a wrapped worker"
kill -0 "$worker" || fail "--fix stopped a wrapped worker"
[ "$(cat "$FAKE/servers")" = "$server" ] || fail "--fix replaced a wrapped Herdr server"
kill -0 "$server" || fail "--fix stopped a wrapped Herdr server"
pass "a declared unit that wraps its program without exec owns it"

new_case
declare_system_units "$(id -un)"
# Short, because a socket path is bounded and the runner nests TMPDIR deeply.
ln -s "$FAKE" "$C/ln"
doctor 0 --fix
assert_contains "$OUT" 'check herdr-server=ok:' "a server bound through a symlinked path was not the unit's"
server=$(cat "$FAKE/servers")
: > "$LOG"
doctor 0 --fix
[ ! -s "$LOG" ] || fail "--fix restarted a server bound through a symlinked path: $(cat "$LOG")"
kill -0 "$server" || fail "--fix stopped a server bound through a symlinked path"
pass "a server that bound its socket through a symlinked path is still its unit's"

# A secondmate home with one recorded endpoint, and a capture of it run as a
# real worker job, which is what a parent's read does.
seed_endpoint() {
  mkdir -p "$C/project/bin" "$C/project/state/parent-route"
  printf 'mate\n' > "$C/project/.fm-secondmate-home"
  : > "$C/project/AGENTS.md"
  printf '%s\n' window=fm-remote:w1:p1 "worktree=$C/project" "project=$C/project" backend=herdr \
    endpoint_task_id=mate herdr_session=fm-remote herdr_workspace_id=w1 herdr_tab_id=w1:t1 \
    herdr_pane_id=w1:p1 > "$C/project/state/parent-route/mate.meta"
}

capture_job() { # [env assignment...]
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  in_account env "$@" bash -c '. "$1/bin/fm-remote-job-lib.sh"
    fm_remote_job_stage "$HOME" "$1" "$2" fm-remote-secondmate-control.sh capture mate < /dev/null > /dev/null || { echo "$FM_REMOTE_JOB_ERROR"; exit 1; }
    fm_remote_job_wait "$HOME" "$FM_REMOTE_JOB_ID" || { echo "$FM_REMOTE_JOB_ERROR"; exit 1; }
    cat "$FM_REMOTE_JOB_STDERR"
    exit "$FM_REMOTE_JOB_EXIT"' _ "$ROOT" "$C/project" 2>&1
}

new_case
declare_system_units "$(id -un)"
doctor 0 --fix
seed_endpoint
kill -KILL -- "-$(cat "$FAKE/system-$HERDR.pid")"
: > "$LOG"
: > "$FAKE/servers"
out=$(capture_job) || fail "a capture with the Herdr unit stopped failed: $out"
assert_grep "sudo systemctl start $HERDR" "$LOG" "a worker job did not start the Herdr unit"
assert_no_grep restart "$LOG" "a worker job restarted a service"
[ "$(cat "$FAKE/servers")" = "$(cat "$FAKE/system-$HERDR.pid")" ] || fail "a Herdr server runs outside its unit: $(cat "$FAKE/servers")"
kill -KILL -- "-$(cat "$FAKE/system-$HERDR.pid")"
touch "$FAKE/sudo-denied"
: > "$FAKE/servers"
out=$(capture_job) || true
assert_contains "$out" "could not start the system unit $HERDR: sudo: a password is required" "the refused start was not named"
[ ! -s "$FAKE/servers" ] || fail "a server was started after its unit was refused"
pass "a worker job starts the stopped Herdr unit and never a server of its own"

new_case
seed_endpoint
stray env FM_REMOTE_JOB_STATE_ROOT="$C/jobs" "$ROOT/bin/fm-remote-job-worker.sh"
for _ in $(seq 1 200); do
  [ -f "$C/jobs/worker.ready" ] && break
  sleep 0.05
done
capture_job FM_REMOTE_JOB_STATE_ROOT="$C/jobs" FM_REMOTE_JOB_TIMEOUT=5 > /dev/null || true
[ ! -s "$LOG" ] || fail "a job from an isolated queue reached systemd: $(cat "$LOG")"
[ -s "$FAKE/servers" ] || fail "an isolated queue did not start its own Herdr server"
pass "a job from an isolated queue never reaches the account's services"

new_case
declare_system_units "$(id -un)"
printf '' > "$FAKE/system-$HERDR.static"
doctor 1 --fix
assert_contains "$OUT" "check herdr-service=human: this host's system unit $HERDR does not start at boot (static)" "a static unit nothing pulls in passed"
printf 'multi-user.target\n' > "$FAKE/system-$HERDR.static"
doctor 0
pass "a static system unit counts as starting at boot only when another unit pulls it in"

rm -f "$FAKE/system-$HERDR.static"
printf '' > "$FAKE/system-$HERDR.linked"
doctor 1
assert_contains "$OUT" "check herdr-service=human: this host's system unit $HERDR does not start at boot (linked)" "a linked unit nothing pulls in passed"
printf 'firstmate.target\n' > "$FAKE/system-$HERDR.linked"
doctor 0
pass "a linked system unit counts as starting at boot only when another unit pulls it in"

# --- per-account names, for a second account on one host ---------------------

# Every path that resolves a unit uses the per-account names, and nothing else.
assert_account_units_serve() { # <what is declared>
  local out
  doctor 0 --fix
  assert_contains "$OUT" 'check lingering=skip: this host declares' "$1: declared units still required lingering"
  assert_contains "$OUT" "check remote-job-worker=ok: this host declares the system unit $MY_JOB" "$1: the worker unit was not found"
  assert_contains "$OUT" "check remote-job-worker-loaded=ok: the system unit $MY_JOB runs the worker" "$1: the worker is not the unit's"
  assert_contains "$OUT" "check herdr-service=ok: this host declares the system unit $MY_HERDR" "$1: the Herdr unit was not found"
  assert_contains "$OUT" "fix herdr-service=applied: session fm-remote runs under the system unit $MY_HERDR" "$1: the Herdr repair named another unit"
  assert_grep "sudo systemctl restart $MY_JOB" "$LOG" "$1: the worker unit was not restarted through sudo -n"
  assert_grep "sudo systemctl restart $MY_HERDR" "$LOG" "$1: the Herdr unit was not restarted through sudo -n"

  kill -KILL -- "-$(cat "$FAKE/system-$MY_JOB.pid")"
  rm -f "$A/.firstmate/remote-job/worker.ready"
  ensure > "$LOG.ensure" || fail "$1: an ordinary command could not restart the worker's unit: $(cat "$LOG.ensure")"
  [ "$(grep -cF "sudo systemctl restart $MY_JOB" "$LOG")" -eq 2 ] || fail "$1: an ordinary command started the worker some other way: $(cat "$LOG")"

  seed_endpoint
  kill -KILL -- "-$(cat "$FAKE/system-$MY_HERDR.pid")"
  out=$(capture_job) || fail "$1: a capture with the Herdr unit stopped failed: $out"
  assert_grep "sudo systemctl start $MY_HERDR" "$LOG" "$1: a worker job did not start the Herdr unit"

  assert_no_grep "$JOB" "$LOG" "$1: the default worker unit was touched"
  assert_no_grep "$HERDR" "$LOG" "$1: the default Herdr unit was touched"
  ! grep -q '^user ' "$LOG" || fail "$1: user units were touched: $(cat "$LOG")"
  assert_absent "$UNITS" "$1: user units were written"
}

new_case
printf 'no\n' > "$FAKE/linger"
touch "$FAKE/no-user-manager"
declare_account_units "$(id -un)"
assert_account_units_serve "per-account names only"
pass "system units under per-account names serve an account without lingering or a user manager"

new_case
printf 'no\n' > "$FAKE/linger"
touch "$FAKE/no-user-manager"
declare_system_units somebody-else
declare_account_units "$(id -un)"
assert_account_units_serve "default names owned by another account"
pass "a second account runs its own units beside the account that has the default names"

new_case
declare_system_units "$(id -un)"
declare_account_units "$(id -un)"
assert_account_units_serve "both names for this account"
pass "per-account names win when both forms run as this account"

new_case
declare_system_units "$(id -un)"
declare_account_units somebody-else
doctor 0 --fix
assert_contains "$OUT" "check remote-job-worker-loaded=ok: the system unit $JOB runs the worker" "the default worker unit was not used"
assert_contains "$OUT" "check herdr-service=ok: this host declares the system unit $HERDR" "the default Herdr unit was not used"
assert_no_grep "$MY_JOB" "$LOG" "another account's worker unit was touched"
assert_no_grep "$MY_HERDR" "$LOG" "another account's Herdr unit was touched"
rm -f "$FAKE/system-$JOB.declared" "$FAKE/system-$HERDR.declared"
printf 'no\n' > "$FAKE/linger"
doctor 1
assert_contains "$OUT" 'check lingering=human: lingering is off' "another account's units were taken for this account's"
assert_contains "$OUT" "or declare $MY_JOB and $MY_HERDR there as system units that run as $(id -un)" "the gap did not name units this account can always have"
pass "a per-account unit that runs as another account is ignored"

new_case
declare_account_units "$(id -un)"
touch "$FAKE/system-$MY_HERDR.masked"
doctor 1 --fix
assert_contains "$OUT" "check herdr-service=human: this host's system unit $MY_HERDR cannot be used (masked)" "an unusable per-account unit was passed over"
assert_absent "$UNITS" "a user unit was written beside an unusable per-account unit"
pass "a per-account unit systemd cannot use is reported, not replaced"

new_case
doctor 0 --fix
declare_account_units "$(id -un)"
: > "$LOG"
doctor 1
assert_contains "$OUT" "check remote-job-worker=fixable: the user unit $JOB would start beside the system unit $MY_JOB" "a replaced worker unit passed"
assert_contains "$OUT" "check herdr-service=fixable: the user unit $HERDR would start beside the system unit $MY_HERDR" "a replaced Herdr unit passed"
[ ! -s "$LOG" ] || fail "a read-only doctor run changed a service: $(cat "$LOG")"
doctor 0 --fix
for unit in "$JOB" "$HERDR"; do
  assert_grep "user stop $unit" "$LOG" "the replaced user unit $unit was not stopped"
  assert_absent "$UNITS/$unit" "the replaced user unit $unit was not removed"
  assert_absent "$UNITS/default.target.wants/$unit" "the replaced user unit $unit is still enabled"
done
assert_contains "$OUT" "check remote-job-worker-loaded=ok: the system unit $MY_JOB runs the worker" "the worker was not moved into the per-account unit"
pass "--fix removes the user units that per-account system units replace"

# --- user units a system unit replaces ---------------------------------------

new_case
doctor 0 --fix
declare_system_units "$(id -un)"
: > "$LOG"
doctor 1
assert_contains "$OUT" "check remote-job-worker=fixable: the user unit $JOB would start beside" "a replaced worker unit passed"
assert_contains "$OUT" "check herdr-service=fixable: the user unit $HERDR would start beside" "a replaced Herdr unit passed"
[ ! -s "$LOG" ] || fail "a read-only doctor run changed a service: $(cat "$LOG")"
doctor 0 --fix
for unit in "$JOB" "$HERDR"; do
  assert_absent "$UNITS/$unit" "the replaced user unit $unit was not removed"
  assert_absent "$UNITS/default.target.wants/$unit" "the replaced user unit $unit is still enabled"
  removed=$(grep -n -m1 -F "user disable $unit" "$LOG" | cut -d: -f1)
  restarted=$(grep -n -m1 -F "sudo systemctl restart $unit" "$LOG" | cut -d: -f1)
  [ -n "$removed" ] && [ -n "$restarted" ] && [ "$removed" -lt "$restarted" ] \
    || fail "$unit was not disabled before the system unit restarted: $(cat "$LOG")"
done
pass "--fix removes the user units that declared system units replace"

new_case
doctor 0 --fix
old=("$(cat "$FAKE/user-$JOB.pid")" "$(cat "$FAKE/user-$HERDR.pid")")
rm -f "$UNITS/$JOB" "$UNITS/$HERDR"
declare_system_units "$(id -un)"
: > "$LOG"
doctor 0 --fix
assert_grep "user stop $JOB" "$LOG" "a running worker unit without its file was not stopped"
assert_grep "user stop $HERDR" "$LOG" "a running Herdr unit without its file was not stopped"
for pid in "${old[@]}"; do
  ! kill -0 "$pid" 2>/dev/null || fail "a replaced user unit is still running (pid $pid)"
done
pass "a replaced user unit is stopped even after its file is gone"

mkdir -p "$UNITS/default.target.wants"
printf '[Unit]\n' > "$UNITS/$JOB"
ln -s "../$JOB" "$UNITS/default.target.wants/$JOB"
touch "$FAKE/no-user-manager"
doctor 0 --fix
assert_absent "$UNITS/$JOB" "without a user manager the replaced unit file stayed"
assert_absent "$UNITS/default.target.wants/$JOB" "without a user manager the replaced unit stayed enabled"
printf '[Unit]\n' > "$C/managed.service"
ln -s "$C/managed.service" "$UNITS/$HERDR"
doctor 1 --fix
assert_contains "$OUT" "check herdr-service=human: the symlinked user unit file $UNITS/$HERDR" "a symlinked user unit was not a human gap"
assert_contains "$OUT" "run 'systemctl --user disable --now $HERDR' on that host, then remove that symlink" "the step would remove the file before disabling"
[ -L "$UNITS/$HERDR" ] || fail "--fix removed a symlinked unit file"
pass "without a user manager the files are removed, and a symlinked unit is left to a person"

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

new_case
mkdir -p "$UNITS"
printf '[Unit]\n' > "$C/managed.service"
ln -s "$C/managed.service" "$UNITS/$JOB"
ln -s "$C/managed.service" "$UNITS/$HERDR"
doctor 1 --fix
for check in remote-job-worker remote-job-worker-loaded remote-job-probe herdr-service herdr-server; do
  assert_contains "$OUT" "check $check=human:" "$check offered a repair through a symlinked user unit"
done
assert_contains "$OUT" "action: herdr-service: remove the symlink $UNITS/$HERDR where it is managed, or declare $MY_HERDR as a system unit" \
  "the symlinked unit gap named no step"
[ ! -s "$LOG" ] || fail "a symlinked user unit was acted on: $(cat "$LOG")"
[ -L "$UNITS/$JOB" ] || fail "--fix replaced the symlinked worker unit"
[ -L "$UNITS/$HERDR" ] || fail "--fix replaced the symlinked Herdr unit"
pass "a symlinked user unit is left to a person on a host that declares none"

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
