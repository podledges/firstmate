#!/usr/bin/env bash
# A remote secondmate on a host its owner lends and takes back.
#
# The real entrypoint, job worker, spawn, send, watcher, bootstrap, handoff, and
# fleet view run over a deterministic ssh boundary, and one fixture state file
# behind the host-availability link closes and reopens the host:
#   1. a launch on a closed host defers with exit 75 and touches nothing there.
#   2. while closed, supervision raises nothing, repairs nothing, and relaunches
#      nothing, even with the endpoint dead.
#   3. requests made while closed are held in order, and reopening delivers each
#      exactly once, including one that landed before its attempt was cut off.
#   4. a backlog handoff stays queued here, or finishes from its outbox.
#   5. the fleet view and crew state say who has the PC.
#   6. the reply listener never records a closed host as caught up.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/remote-herdr-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/remote-herdr-fixture.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-lent-host-e2e)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
PARENT="$TMP_ROOT/parent"
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
INBOX="$REMOTE_HOME/state/parent-route/lab.inbox"
JOBS="$TMP_ROOT/remote-jobs"
DOCTOR_LOG="$TMP_ROOT/doctor.log"
HERDR_STATE="$TMP_ROOT/herdr.state"
HERDR_LOG="$TMP_ROOT/herdr.log"
SSH_LOG="$TMP_ROOT/ssh.log"
LINK="$TMP_ROOT/host-availability"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
WATCH_PID=
KEEPER=
mkdir -p "$PARENT/data" "$PARENT/state" "$PARENT/config" "$PARENT/projects" "$REMOTE_ROOT" "$TMP_ROOT/claims"

cleanup() {
  local pid
  touch "$TMP_ROOT/keeper.stop"
  [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
  FM_HOME="$PARENT" FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims" \
    "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  pid=$(cat "$JOBS/worker.pid" 2>/dev/null || true)
  if [ -n "$pid" ]; then
    (. "$ROOT/bin/fm-remote-job-lib.sh"; fm_remote_job_stop_worker_tree "$pid") || true
  fi
  [ -z "$KEEPER" ] || wait "$KEEPER" 2>/dev/null || true
  chmod -R u+w "$TMP_ROOT" 2>/dev/null || true
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

(cd "$ROOT" && tar --exclude=.git --exclude=.no-mistakes --exclude=data --exclude=state --exclude=config -cf - .) \
  | (cd "$REMOTE_ROOT" && tar -xf -)
# tests/fm-remote-doctor.test.sh owns the real doctor; here it only has to show
# whether it was reached through the real entrypoint.
cat > "$REMOTE_ROOT/bin/fm-remote-doctor.sh" <<SH
#!/usr/bin/env bash
printf 'doctor %s\n' "\$*" >> "$DOCTOR_LOG"
printf 'ok: remote second-mate readiness confirmed on this host\n'
SH
chmod +x "$REMOTE_ROOT/bin/fm-remote-doctor.sh"
install_remote_herdr_fixture "$REMOTE_ROOT" "$HERDR_STATE" "$HERDR_LOG" \
  "$TMP_ROOT/herdr-send-fail" "$TMP_ROOT/herdr.sock"
ln -s "$(command -v tasks-axi)" "$REMOTE_ROOT/bin/tasks-axi"
ln -s "$(command -v node)" "$REMOTE_ROOT/bin/node"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add .
git -C "$REMOTE_ROOT" commit -qm fixture
git init -q --bare "$TMP_ROOT/origin.git"
git -C "$REMOTE_ROOT" remote add origin "file://$TMP_ROOT/origin.git"
git -C "$REMOTE_ROOT" push -q -u origin main
git --git-dir="$TMP_ROOT/origin.git" symbolic-ref HEAD refs/heads/main
printf 'codex\n' > "$PARENT/config/secondmate-harness"
printf '# Projects\n' > "$PARENT/data/projects.md"
printf '## In flight\n\n## Queued\n- [ ] item-one - First item (kind: ship)\n- [ ] item-two - Second item (kind: ship)\n\n## Done\n' \
  > "$PARENT/data/backlog.md"

# Modes: normal; asleep = no answer at all; cut-send = the send runs, then the
# connection drops and the host closes behind it; cut:<command> = the host closes
# under that command, which answers as the entrypoint does for unknown
# completion; drop:<command> = that command's connection is lost.
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
mode=$(cat "$FM_FAKE_MODE" 2>/dev/null || true)
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac; done
shift 2
argv=$(perl -MMIME::Base64=decode_base64 -e 'print join(" ", (split /\0/, decode_base64($ARGV[0]))[0..1])' "$4")
printf '%s\n' "$argv" >> "$FM_FAKE_SSH_LOG"
cd / || exit 91
[ "$mode" != asleep ] || exit 255
[ "$mode" != "drop:$argv" ] || exit 255
[ "$mode" != "busy:$argv" ] || exit 70
[ "$mode" != "died:$argv" ] || exit 125
if [ "$mode" = "cut:$argv" ]; then
  printf 'closed game\n' > "$FM_FAKE_WANT"
  while ! grep -q effective=closed "$FM_HOST_AVAILABILITY_LINK"; do sleep 0.05; done
  printf normal > "$FM_FAKE_MODE"
  printf 'error: this host stopped being available (closed, game) while it was running; completion is unknown\n' >&2
  exit 255
fi
if [ "$mode" = cut-send ] && [ "$argv" = 'fm-remote-secondmate-control.sh send' ]; then
  "$FM_FAKE_ENTRYPOINT" "$@" >/dev/null 2>&1
  printf 'closed game\n' > "$FM_FAKE_WANT"
  while ! grep -q effective=closed "$FM_HOST_AVAILABILITY_LINK"; do sleep 0.05; done
  printf normal > "$FM_FAKE_MODE"
  exit 255
fi
exec "$FM_FAKE_ENTRYPOINT" "$@"
SH
chmod +x "$FAKEBIN/fake-ssh"

lent_env() {
  FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$REMOTE_ROOT" FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims" \
    FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_FAKE_SSH_LOG="$SSH_LOG" FM_FAKE_MODE="$TMP_ROOT/mode" \
    FM_FAKE_WANT="$TMP_ROOT/want" FM_FAKE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
    FM_HOST_AVAILABILITY_LINK="$LINK" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
    FM_REMOTE_JOB_STATE_ROOT="$JOBS" FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 \
    FM_REMOTE_REPLY_WAIT_SECONDS=5 "$@"
}

# The host's own service: rewrites the state line from the wanted state.
keeper() {
  local effective reason
  while [ ! -e "$TMP_ROOT/keeper.stop" ]; do
    read -r effective reason < "$TMP_ROOT/want"
    printf 'v=1 mode=lend effective=%s reason=%s power=away since=1 updated=%s\n' \
      "$effective" "$reason" "$(date +%s)" > "$TMP_ROOT/state-line.tmp"
    mv -f "$TMP_ROOT/state-line.tmp" "$TMP_ROOT/state-line"
    sleep 0.2
  done
}
host() { # <effective> <reason>
  printf '%s %s\n' "$1" "$2" > "$TMP_ROOT/want"
  until grep -q "effective=$1 reason=$2" "$TMP_ROOT/state-line" 2>/dev/null; do sleep 0.05; done
}
printf 'open ok\n' > "$TMP_ROOT/want"
printf normal > "$TMP_ROOT/mode"
ln -s "$TMP_ROOT/state-line" "$LINK"
keeper &
# shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
KEEPER=$!

records() { find "$INBOX" -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }
bodies() { find "$INBOX" -name '*.msg' -exec cat {} + 2>/dev/null; }
held() { find "$PARENT/state/send-queue" -maxdepth 1 \( -name '*.pending' -o -name '*.sending' \) 2>/dev/null | wc -l | tr -d ' '; }
count() { if [ -f "$2" ]; then grep -c -- "$1" "$2" || true; else echo 0; fi; } # <pattern> <file>
tabs() { count '^tab create' "$HERDR_LOG"; }
reached() { count "$1" "$SSH_LOG"; }

watch_start() {
  touch "$PARENT/state/home-summary.json"
  FM_SECONDMATE_LIVENESS_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 lent_env exec "$ROOT/bin/fm-watch.sh" \
    > "$TMP_ROOT/watch.out" 2> "$TMP_ROOT/watch.err" &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  WATCH_PID=$!
}
watch_stop() {
  kill "$WATCH_PID" 2>/dev/null || true
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
}
# Supervise for <seconds>, or until <function> succeeds. A watcher that exits on
# a wake is restarted, as the real supervision cycle does.
supervise() { # <seconds> [function]
  local deadline=$((SECONDS + $1))
  [ -n "$WATCH_PID" ] || watch_start
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -n "${2:-}" ] && "$2"; then break; fi
    if ! kill -0 "$WATCH_PID" 2>/dev/null; then
      cat "$TMP_ROOT/watch.out" >> "$TMP_ROOT/wakes"
      watch_start
    fi
    sleep 0.2
  done
  watch_stop
  cat "$TMP_ROOT/watch.out" >> "$TMP_ROOT/wakes"
}

lent_env env FM_SECONDMATE_CHARTER='Overflow work.' FM_SECONDMATE_SCOPE='overflow' \
  "$ROOT/bin/fm-remote-home-seed.sh" lab lent-pc "$REMOTE_ROOT" "$REMOTE_HOME" --no-projects \
  > "$TMP_ROOT/seed.out" 2>&1 || fail "seeding failed: $(cat "$TMP_ROOT/seed.out")"

# --- 1. launch ---------------------------------------------------------------
host closed mode-mine
: > "$DOCTOR_LOG"
rc=0
lent_env "$ROOT/bin/fm-spawn.sh" lab --secondmate > "$TMP_ROOT/spawn.out" 2>&1 || rc=$?
expect_code 75 "$rc" "launch on a closed host"
assert_grep 'deferred: remote secondmate lab was not launched on lent-pc: the owner has the PC' \
  "$TMP_ROOT/spawn.out" "a deferred launch did not say why"
[ ! -s "$DOCTOR_LOG" ] || fail "a closed host was checked or repaired: $(cat "$DOCTOR_LOG")"
[ "$(tabs)" = 0 ] || fail "a closed host was launched on"
assert_absent "$PARENT/state/lab.meta" "a deferred launch published a task record"
host open ok
lent_env "$ROOT/bin/fm-spawn.sh" lab --secondmate > "$TMP_ROOT/spawn.out" 2>&1 \
  || fail "launch on an open host failed: $(cat "$TMP_ROOT/spawn.out")"
pass "a launch on a closed host defers and touches nothing; the same launch works once open"

# The fake reports "<command> <first argument>", which is empty for the doctor.
for step in 'fm-remote-doctor.sh ' 'fm-remote-inherit.sh absent' 'fm-remote-secondmate-control.sh launch'; do
  host open ok
  printf 'cut:%s' "$step" > "$TMP_ROOT/mode"
  rc=0
  lent_env "$ROOT/bin/fm-spawn.sh" lab --secondmate > "$TMP_ROOT/spawn.out" 2>&1 || rc=$?
  expect_code 75 "$rc" "launch cut off by the host closing during $step"
done
host open ok
printf 'drop:fm-remote-secondmate-control.sh launch' > "$TMP_ROOT/mode"
rc=0
lent_env "$ROOT/bin/fm-spawn.sh" lab --secondmate > "$TMP_ROOT/spawn.out" 2>&1 || rc=$?
expect_code 255 "$rc" "launch lost on an open host"
assert_grep 'launch completion is unknown' "$TMP_ROOT/spawn.out" "a genuine transport loss changed its wording"
printf normal > "$TMP_ROOT/mode"
pass "a host that closes under a launch defers it; a lost link to an open host does not"

# --- 2. quiet while closed ---------------------------------------------------
host frozen game
pane=$(sed -n 's/^herdr_pane_id=//p' "$REMOTE_HOME/state/parent-route/lab.meta")
jq --arg p "$pane" '.typed |= with_entries(select(.key != $p)) | .working |= with_entries(select(.key != $p))' \
  "$HERDR_STATE" > "$TMP_ROOT/dead" && mv "$TMP_ROOT/dead" "$HERDR_STATE"
: > "$DOCTOR_LOG"
tabs_before=$(tabs)
rm -f "$PARENT/state/.wake-queue"
BOOT=$(lent_env "$ROOT/bin/fm-bootstrap.sh" 2>&1)
assert_contains "$BOOT" 'BOOTSTRAP_INFO: secondmate lab: waiting for lent-pc: the owner is gaming' \
  "session start did not record the wait"
for alarm in SECONDMATE_LIVENESS SECONDMATE_SYNC NUDGE_SECONDMATES; do
  assert_not_contains "$BOOT" "$alarm: secondmate lab" "session start raised $alarm for a frozen host"
done
[ ! -s "$DOCTOR_LOG" ] || fail "session start ran the readiness check or repair on a frozen host"
: > "$TMP_ROOT/wakes"
supervise 6
printf asleep > "$TMP_ROOT/mode"
asks=$(reached 'fm-host-availability.sh status')
probes=$(reached 'control.sh state')
supervise 4
[ "$(reached 'control.sh state')" -gt "$probes" ] || fail "a sleeping host was not probed"
[ "$(reached 'fm-host-availability.sh status')" = "$asks" ] \
  || fail "a sleeping host with a refusal note cost a second connection on a tick"
connections=$(wc -l < "$SSH_LOG")
assert_contains "$(lent_env "$ROOT/bin/fm-crew-state.sh" lab)" 'state: paused' "a sleeping refused host was not a wait"
[ "$(wc -l < "$SSH_LOG")" = "$((connections + 1))" ] || fail "crew state connected to a sleeping host twice"
printf normal > "$TMP_ROOT/mode"
[ ! -s "$PARENT/state/.wake-queue" ] || fail "a closed host raised a wake: $(cat "$PARENT/state/.wake-queue")"
assert_no_grep 'secondmate lab' "$TMP_ROOT/wakes" "a closed host was reported"
[ "$(tabs)" = "$tabs_before" ] || fail "a dead endpoint was relaunched on a frozen host"
assert_absent "$PARENT/state/.secondmate-relaunch-lab" "a frozen host spent a relaunch attempt"
pass "a frozen or sleeping host raises nothing, repairs nothing, and relaunches nothing"

# --- 5. what a person sees ---------------------------------------------------
STATE_LINE=$(lent_env "$ROOT/bin/fm-crew-state.sh" lab)
assert_contains "$STATE_LINE" 'state: paused' "crew state did not read a frozen host as a wait"
assert_contains "$STATE_LINE" 'the owner is gaming' "crew state did not say why"
VIEW=$(lent_env "$ROOT/bin/fm-fleet-view.sh")
assert_contains "$VIEW" 'waiting: the owner is gaming' "the fleet view did not say the owner is gaming"
host closed mode-mine
VIEW=$(lent_env "$ROOT/bin/fm-fleet-view.sh")
assert_contains "$VIEW" 'waiting: the owner has the PC' "the fleet view did not say the owner has the PC"
pass "the fleet view and crew state say who has the PC"

# --- 3. held requests --------------------------------------------------------
before=$(records)
for text in 'first held request' 'second held request'; do
  rc=0
  lent_env "$ROOT/bin/fm-send.sh" fm-lab "$text" 2> "$TMP_ROOT/send.err" || rc=$?
  expect_code 4 "$rc" "request to a closed host"
  assert_grep 'Do not resend' "$TMP_ROOT/send.err" "a held request did not say it is held"
done
[ "$(held)" = 2 ] || fail "expected 2 held requests, found $(held)"
sends=$(reached 'control.sh send')
FM_PENDING_REPLY_GRACE_SECS=0 supervise 5
[ "$(held)" = 2 ] || fail "a held request left the outbox while the host was closed"
[ "$(records)" = "$before" ] || fail "a request reached a closed host"
[ "$(reached 'control.sh send')" = "$sends" ] || fail "held requests were retried against a closed host"
[ "$(count pending-reply "$PARENT/state/lab.status")" = 0 ] || fail "a held request was escalated as lost"
[ ! -s "$PARENT/state/.wake-queue" ] || fail "holding requests raised a wake"

# Reopening delivers both once, in order, and only then recovers the endpoint.
host open ok
all_delivered() { [ "$(held)" = 0 ]; }
supervise 150 all_delivered
[ "$(held)" = 0 ] || fail "reopening did not deliver the held requests: $(cat "$TMP_ROOT/watch.err")"
relaunched() { [ "$(count relaunched "$PARENT/state/.secondmate-relaunch-lab")" -ge 1 ]; }
supervise 60 relaunched
[ "$(bodies | grep -c 'first held request')" = 1 ] || fail "the first request was not recorded exactly once"
[ "$(bodies | grep -c 'second held request')" = 1 ] || fail "the second request was not recorded exactly once"
first=$(grep -l 'first held request' "$INBOX"/*.msg "$INBOX"/handled/*.msg 2>/dev/null)
second=$(grep -l 'second held request' "$INBOX"/*.msg "$INBOX"/handled/*.msg 2>/dev/null)
[[ "${first##*/}" < "${second##*/}" ]] || fail "held requests were delivered out of order"
[ "$(tabs)" -gt "$tabs_before" ] || fail "the dead endpoint was not relaunched after reopening"
pass "requests held while closed deliver in order, exactly once, on reopening"

printf cut-send > "$TMP_ROOT/mode"
rc=0
lent_env "$ROOT/bin/fm-send.sh" fm-lab 'request cut off mid-delivery' 2> "$TMP_ROOT/send.err" || rc=$?
expect_code 4 "$rc" "request cut off by the host closing"
[ "$(bodies | grep -c 'request cut off mid-delivery')" = 1 ] || fail "the cut-off fixture did not land its first attempt"
host open ok
supervise 150 all_delivered
[ "$(held)" = 0 ] || fail "the cut-off request was not settled after reopening"
[ "$(bodies | grep -c 'request cut off mid-delivery')" = 1 ] || fail "a cut-off request was recorded twice"
pass "a request that landed before its attempt was cut off is not recorded twice"

# A replay that died with its watcher, after the mate had already answered.
tick() {
  # shellcheck disable=SC2016 # expanded by the inner shell
  lent_env env FM_TASK_INBOX_LOCK_WAIT_SECS="${LOCK_WAIT:-10}" bash -c \
    '. "$1/bin/fm-send-queue-lib.sh"; fm_send_queue_tick "$2" "$2/state" "$1/bin/fm-send.sh"' \
    _ "$ROOT" "$PARENT" >/dev/null
}
host closed mode-mine
rc=0
lent_env "$ROOT/bin/fm-send.sh" fm-lab 'answered before retirement' 2> "$TMP_ROOT/send.err" || rc=$?
expect_code 4 "$rc" "request to a closed host"
queued=$(find "$PARENT/state/send-queue" -maxdepth 1 -name '*.pending')
corr_rec="$PARENT/state/pending-replies/$(cat "$queued/corr")"
cp -R "$queued" "$TMP_ROOT/claimed"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
tick
printf 'phase=resolved\n' >> "$corr_rec"
cp -R "$TMP_ROOT/claimed" "${queued%.pending}.sending"
tick
[ "$(held)" = 0 ] || fail "an answered request was not retired"
[ -z "$(find "$PARENT/state/send-queue" -maxdepth 1 -name '*.failed')" ] || fail "an answered request was quarantined"
[ "$(bodies | grep -c 'answered before retirement')" = 1 ] || fail "an answered request was recorded twice"
pass "a held request already delivered and answered is retired, not quarantined"

# A follow-up naming an earlier delivered correlation still needs its own delivery.
quoted=$(bodies | grep 'first held request' | grep -oE 'corr=[a-f0-9]{16}' | head -1)
[ -n "$quoted" ] || fail "no delivered correlation to quote"
host closed mode-mine
rc=0
lent_env "$ROOT/bin/fm-send.sh" fm-lab "follow-up on $quoted" 2> "$TMP_ROOT/send.err" || rc=$?
expect_code 4 "$rc" "follow-up to a closed host"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
tick
[ "$(held)" = 0 ] || fail "the follow-up did not leave the outbox"
[ "$(bodies | grep -c "follow-up on $quoted")" = 1 ] || fail "a follow-up quoting a delivered correlation was not delivered once"
pass "a held follow-up quoting a delivered correlation is delivered on reopening"

printf 'needs-decision [key=choice]: pick one\n' >> "$PARENT/state/lab.status"
host closed mode-mine
for text in 'answer alpha' 'answer bravo'; do
  rc=0
  lent_env "$ROOT/bin/fm-send.sh" fm-lab --resolve-key choice "$text" 2> "$TMP_ROOT/send.err" || rc=$?
  expect_code 4 "$rc" "decision answer to a closed host"
done
host open ok
rm -f "$PARENT/state/.host-availability-lab"
tick
[ "$(held)" = 0 ] || fail "a second answer to one key stayed held"
[ -z "$(find "$PARENT/state/send-queue" -maxdepth 1 -name '*.failed')" ] || fail "a second answer to one key was quarantined"
[ "$(bodies | grep -c 'answer alpha')" = 1 ] || fail "the first answer was not recorded exactly once"
[ "$(bodies | grep -c 'answer bravo')" = 1 ] || fail "the second answer was not recorded exactly once"
first=$(grep -l 'answer alpha' "$INBOX"/*.msg "$INBOX"/handled/*.msg 2>/dev/null)
second=$(grep -l 'answer bravo' "$INBOX"/*.msg "$INBOX"/handled/*.msg 2>/dev/null)
[[ "${first##*/}" < "${second##*/}" ]] || fail "held answers were delivered out of order"
[ "$(count '^resolved \[key=choice\]' "$PARENT/state/lab.status")" = 1 ] || fail "the answered decision was not closed once"
pass "two held answers to one decision both arrive"

# A replay that meets a busy lock or an unready worker waits for its next turn.
still_held() { # <why>
  [ "$(held)" = 1 ] || fail "$1: the request did not stay held"
  [ -z "$(find "$PARENT/state/send-queue" -maxdepth 1 -name '*.failed')" ] || fail "$1: the request was quarantined"
  rm -f "$PARENT"/state/send-queue/*.pending/attempted-epoch
}
host closed mode-mine
rc=0
lent_env "$ROOT/bin/fm-send.sh" fm-lab 'held through a slow restart' 2> "$TMP_ROOT/send.err" || rc=$?
expect_code 4 "$rc" "request to a closed host"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'busy:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
tick
still_held "an unready remote worker"
printf 'died:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
tick
still_held "a remote worker that died during the job"
printf normal > "$TMP_ROOT/mode"
meta_lock=$(. "$ROOT/bin/fm-wake-lib.sh"; fm_meta_lock_path "$PARENT/state/lab.meta")
rm -f "$TMP_ROOT/lock.release"
# shellcheck disable=SC2016 # expanded by the inner shell
FM_HOME="$PARENT" bash -c '. "$1"; fm_lock_acquire_wait "$2"; touch "$3.held"
  while [ ! -e "$3" ]; do sleep 0.05; done; fm_lock_release "$2"' \
  _ "$ROOT/bin/fm-wake-lib.sh" "$meta_lock" "$TMP_ROOT/lock.release" &
# shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
locker=$!
until [ -e "$TMP_ROOT/lock.release.held" ]; do sleep 0.05; done
LOCK_WAIT=0 tick
touch "$TMP_ROOT/lock.release"
wait "$locker"
still_held "a busy parent record lock"
tick
[ "$(held)" = 0 ] || fail "the request did not deliver once the trouble cleared"
[ "$(bodies | grep -c 'held through a slow restart')" = 1 ] || fail "the retried request was not recorded exactly once"
pass "a held request survives lock contention and an unready or dead worker"

# Failing against an open host is reported once, after the bound.
opened() { count '^blocked \[key=held-send-' "$PARENT/state/lab.status"; }
closed_again() { count '^resolved \[key=held-send-' "$PARENT/state/lab.status"; }
retry() { rm -f "$PARENT"/state/send-queue/*.pending/attempted-epoch; tick; }
age_failure() {
  local since
  since=$(find "$PARENT/state/send-queue" -name failing-since)
  [ -n "$since" ] || fail "a failure against an open host was not timed"
  printf '%s' "$(($(date +%s) - 601))" > "$since"
}
host closed mode-mine
rc=0
lent_env "$ROOT/bin/fm-send.sh" fm-lab 'held against a broken worker' 2> "$TMP_ROOT/send.err" || rc=$?
expect_code 4 "$rc" "request to a closed host"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'busy:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
tick
retry
[ "$(opened)" = 0 ] || fail "a blocker was raised before the bound"
age_failure
host closed mode-mine
printf normal > "$TMP_ROOT/mode"
retry
retry
[ -z "$(find "$PARENT/state/send-queue" -name failing-since)" ] || fail "time on a closed host still counts"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'busy:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
retry
[ "$(opened)" = 0 ] || fail "closed time counted toward the bound"
age_failure
retry
retry
[ "$(opened)" = 1 ] || fail "expected one blocker after the bound, found $(opened)"
assert_grep 'exit 70 on lent-pc' "$PARENT/state/lab.status" "the blocker did not name the host and exit status"
[ "$(closed_again)" = 0 ] || fail "the blocker was resolved while still failing"
printf normal > "$TMP_ROOT/mode"
retry
[ "$(held)" = 0 ] || fail "the request did not deliver once the worker recovered"
[ "$(closed_again)" = 1 ] || fail "delivery did not resolve the blocker"
printf 'blocked [key=held-send-probe]: parent delivery trouble\n' > "$TMP_ROOT/own.status"
# shellcheck disable=SC2016 # expanded by the inner shell
own=$(bash -c '. "$1"; status_own_open_decisions "$2"' _ "$ROOT/bin/fm-classify-lib.sh" "$TMP_ROOT/own.status")
[ -z "$own" ] || fail "a held-request blocker was counted as the mate's own: $own"
pass "a request failing against an open host raises one blocker that delivery resolves"

# A host that closes under a relaunch or a config reread is deferred too.
printf 'cut:fm-remote-secondmate-control.sh relaunch' > "$TMP_ROOT/mode"
rc=0
lent_env "$ROOT/bin/fm-remote-secondmate-relaunch.sh" lab codex default default > "$TMP_ROOT/relaunch.out" 2>&1 || rc=$?
expect_code 75 "$rc" "relaunch cut off by the host closing"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'codex\n' > "$PARENT/config/crew-harness"
printf 'cut:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
rc=0
lent_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/push.out" 2>&1 || rc=$?
expect_code 75 "$rc" "config reread cut off by the host closing"
assert_grep 'deferred: the owner is gaming' "$TMP_ROOT/push.out" "a deferred reread did not say why"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
pass "a relaunch or reread cut off by the host closing is deferred"

# A note left over from a closed spell must not defer a host that just answered.
host closed mode-mine
printf 'claude\n' > "$PARENT/config/crew-harness"
rc=0
lent_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/push.out" 2>&1 || rc=$?
expect_code 75 "$rc" "config push to a closed host"
assert_present "$PARENT/state/.host-availability-lab" "the refusal was not remembered"
host open ok
rc=0
lent_env "$ROOT/bin/fm-config-push.sh" > "$TMP_ROOT/push.out" 2>&1 || rc=$?
expect_code 0 "$rc" "config push once the host is lent again"
assert_grep 'config-reread: sent' "$TMP_ROOT/push.out" "a stale note deferred the reread"
pass "a host that just answered is not deferred by an older refusal"

# --- 6. the reply listener ---------------------------------------------------
CAUGHT_UP="$PARENT/state/remote-replies/lab.caught-up"
listen() { FM_REMOTE_REPLY_WAIT_SECONDS=1 lent_env "$ROOT/bin/fm-procevent-remote-reply.sh" source lab > "$TMP_ROOT/listen.out" 2>&1; }
host closed mode-mine
rm -f "$CAUGHT_UP"
rc=0; listen || rc=$?
expect_code 75 "$rc" "a refused read must relisten"
[ ! -s "$TMP_ROOT/listen.out" ] || assert_no_grep '^schema=' "$TMP_ROOT/listen.out" "a refused read produced a delta"
assert_absent "$CAUGHT_UP" "a closed host was recorded as caught up"
host open ok
lent_env "$ROOT/bin/fm-on.sh" lab fm-host-availability.sh status > /dev/null || fail "status failed on an open host"
rm -f "$PARENT/state/.host-availability-lab"
rc=0; listen || rc=$?
expect_code 75 "$rc" "a quiet window on an open host"
assert_present "$CAUGHT_UP" "a genuinely quiet window was not recorded as caught up"
pass "a refused reply read relistens without claiming the channel is caught up"

# --- 4. backlog handoff ------------------------------------------------------
host closed mode-mine
supervise 3 # the ordinary probe notices the host closed
cp "$PARENT/data/backlog.md" "$TMP_ROOT/backlog.before"
rc=0
lent_env "$ROOT/bin/fm-backlog-handoff.sh" lab item-one > "$TMP_ROOT/handoff.out" 2>&1 || rc=$?
expect_code 75 "$rc" "handoff to a closed host"
cmp -s "$TMP_ROOT/backlog.before" "$PARENT/data/backlog.md" || fail "a deferred handoff changed the queue"
assert_absent "$PARENT/data/handoff/lab.outbox.md" "a deferred handoff staged an outbox"

# The host closes under the transfer itself: still a wait, not a failure.
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'cut:fm-remote-file.sh put' > "$TMP_ROOT/mode"
rc=0
lent_env "$ROOT/bin/fm-backlog-handoff.sh" lab item-two > "$TMP_ROOT/handoff.out" 2>&1 || rc=$?
expect_code 75 "$rc" "handoff cut off by the host closing"
assert_present "$PARENT/state/.backlog-handoff-lab.held" "a cut-off handoff was not marked held"

# A resume that fails for another reason keeps the marker for the next tick.
host open ok
rm -f "$PARENT/state/.host-availability-lab"
printf 'drop:fm-remote-file.sh put' > "$TMP_ROOT/mode"
: > "$SSH_LOG"
retried() { [ "$(reached 'fm-remote-file.sh put')" -ge 2 ]; }
supervise 60 retried
retried || fail "a failed resume was never retried"
printf normal > "$TMP_ROOT/mode"
item_two_gone() { [ ! -e "$PARENT/data/handoff/lab.outbox.md" ]; }
supervise 90 item_two_gone
item_two_gone || fail "a handoff whose resume had failed never finished"
host closed mode-mine
supervise 3

# Staged earlier, then the host closed: the outbox waits and finishes by itself.
mkdir -p "$PARENT/data/handoff"
printf '## In flight\n\n## Queued\n- [ ] item-three - Staged item (kind: ship)\n\n## Done\n' \
  > "$PARENT/data/handoff/lab.outbox.md"
lent_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/handoff.out" 2>&1 || true
assert_grep 'waits in its outbox: the owner has the PC' "$TMP_ROOT/handoff.out" "a held outbox did not say why"
assert_present "$PARENT/data/handoff/lab.outbox.md" "a held outbox was released"
BOOT=$(lent_env "$ROOT/bin/fm-bootstrap.sh" 2>&1)
assert_not_contains "$BOOT" 'SECONDMATE_HANDOFF: secondmate lab' "a held outbox was raised as a problem"
host open ok
outbox_gone() { [ ! -e "$PARENT/data/handoff/lab.outbox.md" ]; }
supervise 90 outbox_gone
outbox_gone || fail "reopening did not finish the held handoff"
[ "$(grep -c 'item-three' "$REMOTE_HOME/data/backlog.md")" = 1 ] || fail "the held item was not received exactly once"
pass "a handoff to a closed host stays queued, and a staged one finishes on reopening"

# A held handoff failing against an open host is reported once, after the bound.
TRACK="$PARENT/state/.backlog-handoff-lab."
handoff_opened() { count '^blocked \[key=held-handoff-lab\]' "$PARENT/state/lab.status"; }
handoff_closed_again() { count '^resolved \[key=held-handoff-lab\]' "$PARENT/state/lab.status"; }
timed() { [ -e "${TRACK}failing-since" ]; }
untimed() { [ ! -e "${TRACK}failing-since" ]; }
handoff_reported() { [ "$(handoff_opened)" -ge 1 ]; }
handoff_settled() { [ ! -e "${TRACK}held" ]; }
host closed mode-mine
supervise 3
printf '## In flight\n\n## Queued\n- [ ] item-four - Fourth item (kind: ship)\n\n## Done\n' \
  > "$PARENT/data/handoff/lab.outbox.md"
lent_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/handoff.out" 2>&1 || true
assert_present "${TRACK}held" "a handoff to a closed host was not held"
printf 'busy:fm-remote-file.sh put' > "$TMP_ROOT/mode"
host open ok
supervise 60 timed
timed || fail "a held handoff failing against an open host was not timed"
[ "$(handoff_opened)" = 0 ] || fail "a handoff blocker was raised before the bound"
printf '%s' "$(($(date +%s) - 601))" > "${TRACK}failing-since"
host closed mode-mine
supervise 60 untimed
untimed || fail "time on a closed host still counts against a held handoff"
host open ok
supervise 60 timed
timed || fail "the held handoff was not timed again after reopening"
[ "$(handoff_opened)" = 0 ] || fail "closed time counted toward the handoff bound"
printf '%s' "$(($(date +%s) - 601))" > "${TRACK}failing-since"
supervise 60 handoff_reported
supervise 4
[ "$(handoff_opened)" = 1 ] || fail "expected one handoff blocker, found $(handoff_opened)"
assert_grep 'items item-four) has failed with exit 70 on lent-pc' "$PARENT/state/lab.status" \
  "the handoff blocker did not name the items, exit status, and host"
# shellcheck disable=SC2016 # expanded by the inner shell
own=$(bash -c '. "$1"; status_own_open_decisions "$2"' _ "$ROOT/bin/fm-classify-lib.sh" "$PARENT/state/lab.status")
assert_not_contains "$own" 'held-handoff-' "the parent's delivery blocker was counted as the mate's own"
printf normal > "$TMP_ROOT/mode"
supervise 90 handoff_settled
handoff_settled || fail "the held handoff did not finish once the worker recovered"
[ "$(handoff_closed_again)" = 1 ] || fail "delivery did not resolve the handoff blocker"
[ "$(grep -c 'item-four' "$REMOTE_HOME/data/backlog.md")" = 1 ] || fail "the reported item was not received exactly once"
pass "a handoff failing against an open host raises one blocker that delivery resolves"

# A wake refused here, because the mate was never launched, is not a host failure.
failed_resumes() { count 'held backlog handoff could not be finished' "$PARENT/state/.watch-triage.log"; }
more_failed_resumes() { [ "$(failed_resumes)" -ge "$((resumes + 2))" ]; }
host closed mode-mine
supervise 3
mv "$PARENT/state/lab.meta" "$TMP_ROOT/lab.meta.unlaunched"
printf '## In flight\n\n## Queued\n- [ ] item-five - Fifth item (kind: ship)\n\n## Done\n' \
  > "$PARENT/data/handoff/lab.outbox.md"
lent_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/handoff.out" 2>&1 || true
assert_present "${TRACK}held" "a handoff for an unlaunched mate was not held"
host open ok
rm -f "$PARENT/state/.host-availability-lab"
opened_before=$(handoff_opened)
closed_before=$(handoff_closed_again)
reported_again() { [ "$(handoff_opened)" -gt "$opened_before" ]; }
printf 'busy:fm-remote-file.sh put' > "$TMP_ROOT/mode"
supervise 60 timed
timed || fail "a failing handoff to an unlaunched mate was not timed"
printf '%s' "$(($(date +%s) - 601))" > "${TRACK}failing-since"
supervise 60 reported_again
reported_again || fail "a failing handoff to an unlaunched mate raised no blocker"
printf normal > "$TMP_ROOT/mode"
supervise 90 outbox_gone
assert_absent "$PARENT/data/handoff/lab.outbox.md" "the unlaunched mate's handoff was not delivered"
assert_present "${TRACK}wake-pending" "a wake to an unlaunched mate did not stay pending"
assert_absent "${TRACK}failing-since" "the failure timer outlived the host accepting the delivery"
[ "$(handoff_closed_again)" = "$((closed_before + 1))" ] || fail "an accepted delivery left its blocker open"
opened_before=$(handoff_opened)
resumes=$(failed_resumes)
supervise 60 more_failed_resumes
more_failed_resumes || fail "the unlaunched mate's wake was not retried"
[ ! -e "${TRACK}failing-since" ] || printf '%s' "$(($(date +%s) - 601))" > "${TRACK}failing-since"
resumes=$(failed_resumes)
supervise 60 more_failed_resumes
[ "$(handoff_opened)" = "$opened_before" ] || fail "a local wake refusal was reported as a failing host"
assert_absent "${TRACK}failing-since" "a local wake refusal started the host-failure timer"
printf 'busy:fm-remote-secondmate-control.sh send' > "$TMP_ROOT/mode"
mv "$TMP_ROOT/lab.meta.unlaunched" "$PARENT/state/lab.meta"
supervise 60 timed
timed || fail "a receiver wake failing on the mate's open host was not timed"
printf normal > "$TMP_ROOT/mode"
supervise 90 handoff_settled
handoff_settled || fail "the held wake did not finish once the mate was launched"
pass "only a failure on the mate's own host counts against a held handoff"
