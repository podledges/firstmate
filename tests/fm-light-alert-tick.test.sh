#!/usr/bin/env bash
# tests/fm-light-alert-tick.test.sh - the conditions that call the lamp alert
# (bin/fm-light-alert-tick.sh), against real tmux panes on a private socket and a
# recording stand-in for the pulse. No lamp is touched.
#
# What this pins:
#   - a pane frozen behind an on-screen dialog fires pane-blocked, naming it;
#   - an ordinary open decision (empty composer) NEVER does - the line the
#     captain's forty queued decisions sit on;
#   - a typed-but-unsent draft is not a dialog, a focused pane is not hidden from
#     the captain, a pane that is still changing is not stuck;
#   - three stuck workers are ONE pulse per interval, naming how many;
#   - the interval is honoured, the cadence survives a restart, it stops when the
#     condition clears, and the event name and enabled flag are configuration;
#   - fleet-idle needs outstanding work that has STALLED, not a quiet or empty
#     fleet, not a parked decision, and a busy pane that is frozen is not progress.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TICK="$ROOT/bin/fm-light-alert-tick.sh"
TMP_ROOT=$(fm_test_tmproot fm-light-alert-tick)
command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-lat-$$"
SHIM="$TMP_ROOT/shim"
mkdir -p "$SHIM"
printf '#!/usr/bin/env bash\nexec "%s" -L "%s" "$@"\n' "$REAL_TMUX" "$SOCKET" > "$SHIM/tmux"
chmod +x "$SHIM/tmux"
PATH="$SHIM:$PATH"
export PATH
cleanup_tmux() { "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true; }
trap 'cleanup_tmux; fm_test_cleanup' EXIT
tmux new-session -d -s lat -x 120 -y 40 || fail "tmux session"

# Liveness is proven from the kernel's process name, so a pane must run a process
# the shared classifier recognises as an agent. A stand-in symlinked under the
# harness name gives that with no real harness.
STANDIN=$(fm_agent_standin "$TMP_ROOT/standin") || { echo "skip: no agent-named stand-in process available"; exit 0; }
mkdir -p "$TMP_ROOT/agentbin"
ln -s "$STANDIN" "$TMP_ROOT/agentbin/claude"
AGENT_BIN="$TMP_ROOT/agentbin/claude"

# A pane that renders exactly what a stuck Claude Code dialog renders: a selected
# numbered option and the confirm/cancel footer, with the cursor on a pending row.
# Claude Code parks the cursor on the selected option; the escape moves it there.
DIALOG_PANE='printf "%s\n" "  Do you want to proceed?" "  ❯ 1. Yes" "    2. No" "  Enter to confirm · Esc to cancel"; printf "\033[3A\033[12C"'
# The same dialog with the cursor left at the end, which the shared composer
# classifier cannot prove pending: it must still count, because fm-control
# refuses it just the same.
DIALOG_PANE_UNPROVEN='printf "%s\n" "  Do you want to proceed?" "  ❯ 1. Yes" "    2. No" "  Enter to confirm · Esc to cancel"'
# An open decision: the agent idle at an empty composer.
EMPTY_PANE='printf "%s\n" "─────" "❯ " "─────"'

new_world() {  # <name>
  W="$TMP_ROOT/$1"
  rm -rf "$W"
  mkdir -p "$W/state" "$W/config" "$W/data" "$W/wt" "$W/fake"
  cat > "$W/fake/pulse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$2" >> "${FM_FAKE_PULSE_LOG:?}"
SH
  chmod +x "$W/fake/pulse"
  : > "$W/pulses"
  export FM_FAKE_PULSE_LOG="$W/pulses" FM_LIGHT_ALERT_BIN="$W/fake/pulse"
  printf '%s\n' 'tick_interval_secs=30' 'pane_blocked_enabled=1' \
    'pane_blocked_interval_secs=600' 'pane_blocked_dwell_secs=60' \
    'fleet_idle_enabled=0' > "$W/config/light-alert-conditions"
}

# A task whose endpoint is a real tmux window running <cmd>. The watcher's own
# pane-hash marker is what the condition reads for "frozen", so the test sets its
# age explicitly instead of sleeping for minutes.
add_task() {  # <id> <pane-cmd> [frozen-secs] [harness] [kind]
  local id=$1 cmd=$2 frozen=${3:-120} harness=${4:-claude} kind=${5:-ship}
  tmux kill-window -t "lat:fm-$id" 2>/dev/null
  tmux new-window -d -t lat: -n "fm-$id" "bash -c '$cmd; exec $AGENT_BIN 600'"
  sleep 0.8
  printf '%s\n' "window=lat:fm-$id" "endpoint_task_id=$id" "worktree=$W/wt" \
    "project=$W/wt" "harness=$harness" "kind=$kind" "mode=no-mistakes" \
    "backend=tmux" > "$W/state/$id.meta"
  printf 'h\n' > "$W/state/.hash-lat_fm-$id"
  fm_touch_epoch "$(( $(date +%s) - frozen ))" "$W/state/.hash-lat_fm-$id"
}

tick() {
  rm -f "$W/state/.light-alert-tick"
  FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" \
    FM_DATA_OVERRIDE="$W/data" "$TICK" tick >/dev/null 2>&1
}

conf_set() {  # <key> <value>: replace or add one line of the conditions file
  local f="$W/config/light-alert-conditions"
  { grep -v "^$1=" "$f" || true; printf '%s=%s\n' "$1" "$2"; } > "$f.new"
  mv "$f.new" "$f"
}

pulses() { wc -l < "$W/pulses" | tr -d ' '; }

test_dialog_pane_fires_and_names_the_worker() {
  new_world dialog
  add_task stuck1 "$DIALOG_PANE"
  tick
  assert_equals 1 "$(pulses)" "a pane frozen behind a dialog pulses once"
  assert_contains "$(cat "$W/pulses")" "pane-blocked: 1" "the reason carries the event name and the count"
  assert_contains "$(cat "$W/pulses")" "stuck1" "the reason names the worker"
  pass "light-alert-tick: a pane frozen behind a dialog fires pane-blocked"
}

test_dialog_with_an_unproven_composer_still_fires() {
  new_world unproven
  add_task stuck1 "$DIALOG_PANE_UNPROVEN"
  tick
  assert_equals 1 "$(pulses)" "a dialog the classifier cannot prove pending is still a dialog fm-control refuses"
  pass "light-alert-tick: a dialog whose composer reads unproven still fires"
}

test_open_decision_never_fires() {
  new_world decision
  add_task asked1 "$EMPTY_PANE" 7200
  printf 'needs-decision [at=1]: which option?\n' > "$W/state/asked1.status"
  tick
  assert_equals 0 "$(pulses)" "a worker waiting on an answer at an empty composer is queued work, not a stuck worker"
  pass "light-alert-tick: an ordinary open decision never pulses the lamps"
}

test_typed_draft_is_not_a_dialog() {
  new_world draft
  add_task draft1 'printf "%s\n" "─────" "❯ half a thought the captain typed" "─────"'
  tick
  assert_equals 0 "$(pulses)" "an unsent draft is not a dialog"
  pass "light-alert-tick: a typed-but-unsent draft is not mistaken for a dialog"
}

test_still_changing_pane_is_not_stuck() {
  new_world moving
  add_task moving1 "$DIALOG_PANE" 5
  tick
  assert_equals 0 "$(pulses)" "a pane that changed seconds ago has not dwelled"
  pass "light-alert-tick: a pane that is still changing is not stuck"
}

test_dead_endpoint_is_not_this_condition() {
  new_world dead
  add_task gone1 "$DIALOG_PANE"
  tmux kill-window -t "lat:fm-gone1"
  tick
  assert_equals 0 "$(pulses)" "a dead endpoint is recoverable by relaunch, not a captain-only block"
  pass "light-alert-tick: a dead endpoint does not fire"
}

test_three_stuck_workers_are_one_pulse() {
  new_world three
  add_task s1 "$DIALOG_PANE"
  add_task s2 "$DIALOG_PANE"
  add_task s3 "$DIALOG_PANE"
  tick
  assert_equals 1 "$(pulses)" "three stuck workers are one pulse"
  assert_contains "$(cat "$W/pulses")" "pane-blocked: 3" "the one pulse names how many"
  pass "light-alert-tick: three stuck workers are one pulse naming three"
}

test_interval_is_honoured_and_stops_when_clear() {
  new_world cadence
  conf_set pane_blocked_interval_secs 4
  add_task s1 "$DIALOG_PANE"
  tick
  assert_equals 1 "$(pulses)" "first cycle fires"
  tick
  assert_equals 1 "$(pulses)" "inside the interval nothing fires"
  sleep 5
  tick
  assert_equals 2 "$(pulses)" "after the interval it fires again"
  # Clear the condition: the dialog is dismissed and the composer is empty.
  tmux kill-window -t "lat:fm-s1"
  sleep 5
  tick
  assert_equals 2 "$(pulses)" "once the condition clears it stays quiet past the interval"
  tick
  assert_equals 2 "$(pulses)" "and keeps staying quiet"
  pass "light-alert-tick: the interval is honoured over cycles and it stops when the condition clears"
}

test_cadence_survives_a_restart() {
  new_world restart
  add_task s1 "$DIALOG_PANE"
  tick
  assert_equals 1 "$(pulses)" "fires once"
  # A watcher restart loses all in-memory state; only the durable stamp remains.
  tick
  assert_equals 1 "$(pulses)" "a fresh process inside the interval does not re-fire"
  assert_present "$W/state/.light-alert-last-pane-blocked" "the last-fired time is durable"
  pass "light-alert-tick: the cadence survives a process restart"
}

test_event_name_and_enabled_are_configuration() {
  new_world config
  conf_set pane_blocked_enabled 0
  add_task s1 "$DIALOG_PANE"
  tick
  assert_equals 0 "$(pulses)" "disabled means nothing fires"
  conf_set pane_blocked_enabled 1
  printf 'pane_blocked_event=dojo-red-alert\n' >> "$W/config/light-alert-conditions"
  tick
  assert_contains "$(cat "$W/pulses")" "dojo-red-alert: 1" "the event name is whatever the config says"
  assert_present "$W/state/.light-alert-last-dojo-red-alert" "its cadence is keyed on that name"
  assert_no_grep "pane-blocked" "$W/pulses" "the default name is not hardcoded into the reason"
  printf 'pane_blocked_event=../escape\n' >> "$W/config/light-alert-conditions"
  rm -f "$W/pulses"; : > "$W/pulses"
  tick
  assert_equals 0 "$(pulses)" "an event name that is not a plain token is refused, never turned into a path"
  pass "light-alert-tick: the event name, enabled flag and interval are configuration"
}

test_absent_config_disables_everything() {
  new_world absent
  rm -f "$W/config/light-alert-conditions"
  add_task s1 "$DIALOG_PANE"
  tick
  assert_equals 0 "$(pulses)" "a clone with no config alarms on nothing"
  pass "light-alert-tick: an absent config disables every condition"
}

test_failing_pulse_does_not_crash_or_repeat_every_tick() {
  new_world failing
  printf '#!/usr/bin/env bash\nexit 7\n' > "$W/fake/pulse"
  add_task s1 "$DIALOG_PANE"
  tick; rc=$?
  expect_code 0 "$rc" "a failing pulse never fails the caller"
  assert_present "$W/state/.light-alert-last-pane-blocked" "the attempt is stamped, so a failure is not retried on every tick"
  pass "light-alert-tick: a failing pulse is contained and not retried every tick"
}

test_status_reads_without_side_effects() {
  new_world status
  add_task s1 "$DIALOG_PANE"
  out=$(FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" FM_DATA_OVERRIDE="$W/data" "$TICK" status 2>&1)
  assert_contains "$out" "holds now: yes, 1 (s1)" "status shows what holds now"
  assert_equals 0 "$(pulses)" "status never pulses"
  assert_absent "$W/state/.light-alert-last-pane-blocked" "status never stamps the cadence"
  assert_absent "$W/state/.light-alert-progress" "status never starts the progress clock"
  pass "light-alert-tick: status reports without pulsing or stamping"
}

# --- fleet-idle ---------------------------------------------------------------

# A fake crew-state reader: the answer for each task is a file.
write_crew_states() {
  cat > "$W/fake/crew-state" <<'SH'
#!/usr/bin/env bash
f="${FM_FAKE_CREW_DIR:?}/$1"
[ -f "$f" ] && cat "$f" || echo "state: unknown · source: none · no record"
SH
  chmod +x "$W/fake/crew-state"
  mkdir -p "$W/crew"
  export FM_FAKE_CREW_DIR="$W/crew" FM_LIGHT_ALERT_CREW_STATE="$W/fake/crew-state"
}

idle_world() {  # <name>
  new_world "$1"
  write_crew_states
  printf '%s\n' 'tick_interval_secs=30' 'pane_blocked_enabled=0' \
    'fleet_idle_enabled=1' 'fleet_idle_interval_secs=600' \
    'fleet_idle_window_secs=60' > "$W/config/light-alert-conditions"
  printf '## In flight\n- [ ] w1 - one (repo: x) (kind: ship)\n- [ ] w2 - two (repo: x) (kind: ship)\n\n## Queued\n- [ ] q1 - queued (repo: x)\n' > "$W/data/backlog.md"
}

age_scan() { [ ! -e "$W/state/.light-alert-idle-scan" ] || fm_touch_epoch "$(( $(date +%s) - ${1:-600} ))" "$W/state/.light-alert-idle-scan"; }
age_progress() { printf '%s\n' "$(( $(date +%s) - $1 ))" > "$W/state/.light-alert-progress"; age_scan; }

test_idle_first_tick_only_starts_the_clock() {
  idle_world idleclock
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: unknown · source: none · preempted' > "$W/crew/w1"
  tick
  assert_equals 0 "$(pulses)" "the first tick never fires on old history"
  assert_present "$W/state/.light-alert-progress" "it starts the progress clock"
  pass "light-alert-tick: fleet-idle starts its clock on the first tick and never fires on history"
}

test_idle_fires_on_a_stalled_in_flight_worker() {
  idle_world idlefire
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · out of quota' > "$W/crew/w1"
  tick
  age_progress 120
  tick
  assert_equals 1 "$(pulses)" "a stalled in-flight worker with no progress pulses"
  assert_contains "$(cat "$W/pulses")" "fleet-idle" "under the configured idle event name"
  assert_contains "$(cat "$W/pulses")" "w1" "naming the stalled worker"
  pass "light-alert-tick: a stalled in-flight worker with no progress fires fleet-idle"
}

test_idle_not_when_something_is_progressing() {
  idle_world idlebusy
  add_task w1 "$EMPTY_PANE" 5000
  add_task w2 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  echo 'state: working · source: run-step · pipeline step review' > "$W/crew/w2"
  tick
  age_progress 120
  tick
  assert_equals 0 "$(pulses)" "a running pipeline step is useful work even beside a stalled worker"
  pass "light-alert-tick: a worker with a running pipeline step is progress"
}

test_idle_busy_but_frozen_pane_is_not_progress() {
  idle_world idlefrozen
  add_task w1 "$EMPTY_PANE" 5000
  add_task w2 "$EMPTY_PANE" 5000
  echo 'state: failed · source: status-log · died' > "$W/crew/w1"
  echo 'state: working · source: pane · harness busy (pi-ext)' > "$W/crew/w2"
  tick
  age_progress 120
  tick
  assert_equals 1 "$(pulses)" "a busy harness whose pane has not moved is a wedge, not work"
  pass "light-alert-tick: a busy-but-frozen pane is not counted as progress"
}

test_idle_busy_and_moving_pane_is_progress() {
  idle_world idlemoving
  add_task w1 "$EMPTY_PANE" 5000
  add_task w2 "$EMPTY_PANE" 3
  echo 'state: failed · source: status-log · died' > "$W/crew/w1"
  echo 'state: working · source: pane · harness busy (pi-ext)' > "$W/crew/w2"
  tick
  age_progress 120
  tick
  assert_equals 0 "$(pulses)" "a busy worker whose pane is moving is progressing"
  pass "light-alert-tick: a busy worker with a moving pane is progress"
}

test_idle_parked_decisions_are_not_stalled_work() {
  idle_world idleparked
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: parked · source: status-log · awaiting the captain' > "$W/crew/w1"
  tick
  age_progress 120
  tick
  assert_equals 0 "$(pulses)" "a recorded decision for the captain is queued work"
  printf 'fleet_idle_count_decisions=1\n' >> "$W/config/light-alert-conditions"
  tick
  age_progress 120
  tick
  assert_equals 1 "$(pulses)" "count_decisions=1 is the explicit opt-in"
  pass "light-alert-tick: a parked decision is not a stalled worker unless configured"
}

test_idle_ignores_workers_not_in_flight_and_empty_fleet() {
  idle_world idleorphan
  add_task orphan1 "$EMPTY_PANE" 5000
  echo 'state: unknown · source: none · leftover' > "$W/crew/orphan1"
  tick
  age_progress 120
  tick
  assert_equals 0 "$(pulses)" "a leftover record with no in-flight backlog item is not outstanding work"
  rm -f "$W/state/orphan1.meta"
  tick
  assert_equals 0 "$(pulses)" "an empty fleet has nothing to stall"
  pass "light-alert-tick: a leftover record and an empty fleet are not idle"
}

test_idle_paused_and_done_are_not_stalled() {
  idle_world idlepaused
  add_task w1 "$EMPTY_PANE" 5000
  add_task w2 "$EMPTY_PANE" 5000
  echo 'state: paused · source: status-log · waiting on CI' > "$W/crew/w1"
  echo 'state: done · source: status-log · PR open' > "$W/crew/w2"
  tick
  age_progress 120
  tick
  assert_equals 0 "$(pulses)" "a declared wait and a finished worker are not a stopped worker"
  pass "light-alert-tick: paused and done workers are not stalled"
}

test_idle_progress_between_fires_resets_the_clock() {
  idle_world idlegap
  add_task w1 "$EMPTY_PANE" 5000
  add_task w2 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  echo 'state: working · source: run-step · pipeline step review' > "$W/crew/w2"
  tick
  age_progress 120
  printf '%s\n' "$(( $(date +%s) - 10 ))" > "$W/state/.light-alert-last-fleet-idle"
  age_scan
  tick
  echo 'state: done · source: status-log · PR open' > "$W/crew/w2"
  printf '%s\n' "$(( $(date +%s) - 700 ))" > "$W/state/.light-alert-last-fleet-idle"
  tick
  assert_equals 0 "$(pulses)" "progress seen while the event was not yet due still resets the idle clock"
  pass "light-alert-tick: progress between fires is not lost to the due check"
}

test_idle_clock_does_not_go_stale_while_nothing_is_stalled() {
  idle_world idlequiet
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: done · source: status-log · PR open' > "$W/crew/w1"
  tick
  age_progress 5000
  tick
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  tick
  assert_equals 0 "$(pulses)" "a worker that only just stalled has not been idle for the window"
  age_progress 120
  tick
  assert_equals 1 "$(pulses)" "it fires once the stall itself has lasted the window"
  pass "light-alert-tick: the idle window starts when the first stalled worker appears"
}

test_idle_clock_restarts_after_being_disabled() {
  idle_world idlereenable
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  tick
  age_progress 5000
  conf_set fleet_idle_enabled 0
  tick
  conf_set fleet_idle_enabled 1
  tick
  assert_equals 0 "$(pulses)" "re-enabling does not fire on a clock that stood still while disabled"
  pass "light-alert-tick: re-enabling fleet-idle restarts its clock"
}

test_idle_wedged_busy_pane_is_stalled() {
  idle_world idlewedged
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: working · source: pane · harness busy (pi-ext)' > "$W/crew/w1"
  tick
  age_progress 120
  tick
  assert_equals 1 "$(pulses)" "a sole in-flight worker that reads busy over a pane frozen past the window is the idle case"
  assert_contains "$(cat "$W/pulses")" "w1" "naming the wedged worker"
  pass "light-alert-tick: a busy worker with a pane frozen past the window is stalled"
}

test_idle_off_due_scan_is_rate_limited() {
  idle_world idlerate
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  tick
  printf '%s\n' "$(( $(date +%s) - 10 ))" > "$W/state/.light-alert-last-fleet-idle"
  age_scan
  rm -f "$W/state/.light-alert-progress"
  tick
  assert_present "$W/state/.light-alert-progress" "an off-due tick past the scan floor reads the fleet"
  rm -f "$W/state/.light-alert-progress"
  tick
  assert_absent "$W/state/.light-alert-progress" "the next off-due tick inside the floor does not read crew state again"
  pass "light-alert-tick: the off-due fleet scan runs at most once per floor"
}

test_idle_due_scan_is_rate_limited() {
  idle_world idleduerate
  add_task w1 "$EMPTY_PANE" 5000
  echo 'state: blocked · source: status-log · stuck' > "$W/crew/w1"
  tick
  age_progress 120
  : > "$W/crew-calls"
  cat > "$W/fake/crew-state" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${FM_FAKE_CREW_CALLS:?}"
cat "${FM_FAKE_CREW_DIR:?}/$1"
SH
  export FM_FAKE_CREW_CALLS="$W/crew-calls"
  tick
  assert_equals 1 "$(pulses)" "a due tick past the floor scans and fires"
  rm -f "$W/state/.light-alert-last-fleet-idle"
  : > "$W/crew-calls"
  tick
  assert_equals 0 "$(wc -l < "$W/crew-calls" | tr -d ' ')" "a due tick inside the floor does not call crew-state"
  assert_equals 1 "$(pulses)" "and fires nothing"
  pass "light-alert-tick: a due fleet-idle tick inside the scan floor does not read crew state"
}

test_dialog_pane_fires_and_names_the_worker
test_dialog_with_an_unproven_composer_still_fires
test_open_decision_never_fires
test_typed_draft_is_not_a_dialog
test_still_changing_pane_is_not_stuck
test_dead_endpoint_is_not_this_condition
test_three_stuck_workers_are_one_pulse
test_interval_is_honoured_and_stops_when_clear
test_cadence_survives_a_restart
test_event_name_and_enabled_are_configuration
test_absent_config_disables_everything
test_failing_pulse_does_not_crash_or_repeat_every_tick
test_status_reads_without_side_effects
test_idle_first_tick_only_starts_the_clock
test_idle_fires_on_a_stalled_in_flight_worker
test_idle_not_when_something_is_progressing
test_idle_busy_but_frozen_pane_is_not_progress
test_idle_busy_and_moving_pane_is_progress
test_idle_parked_decisions_are_not_stalled_work
test_idle_ignores_workers_not_in_flight_and_empty_fleet
test_idle_paused_and_done_are_not_stalled
test_idle_progress_between_fires_resets_the_clock
test_idle_clock_does_not_go_stale_while_nothing_is_stalled
test_idle_clock_restarts_after_being_disabled
test_idle_wedged_busy_pane_is_stalled
test_idle_off_due_scan_is_rate_limited
test_idle_due_scan_is_rate_limited
