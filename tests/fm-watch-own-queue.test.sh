#!/usr/bin/env bash
# tests/fm-watch-own-queue.test.sh - the watcher's poll of its OWN home's wake
# queue (bin/fm-watch.sh own_wake_queue_tick).
#
# A durable wake row appended by a process other than the watcher - a captain
# inbox note, a sibling script - publishes a fresh pending downtime episode but
# never closes the running cycle. A handling successor also never re-runs its
# recovery check (resurface_after_downtime returns immediately for one), so
# before this poll such a row surfaced only when some unrelated fleet event
# happened to close the watcher. On a quiet machine that wait was unbounded.
#
# The cases below pin the delivery AND the three silences that keep it
# event-driven: an empty queue, an acknowledged row, and a row whose delivery is
# already in flight must never close a cycle. Each silence is what stops the
# poll from becoming a timer or a re-close loop, so each is asserted against a
# watcher that is given several complete poll cycles to misbehave in.
#
# The last cases pin the degradation instead. This watcher runs unattended for
# hours, so a marker it cannot read and either lock it cannot take must leave
# the cycle polling with one diagnostic - never wedge it inside the tick, never
# touch the queue or the watermark on the way past, and never stay latched on a
# cause that has since cleared.
#
# T11 is different from all of them: it pins a KNOWN, UNREMEDIED gap as it
# actually behaves, so that gap can be neither closed nor forgotten in silence.
# Read its comment before changing anything it asserts.
#
# Sibling suites: fm-watch-recovery-loop.test.sh owns the once-per-generation
# announcement, fm-watch-triage.test.sh the signal/stale classification, and
# fm-wake-queue.test.sh the durable queue and acknowledgement contract.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-own-queue)

# Portable mtime in epoch seconds (same reader fm-watch-triage.test.sh uses).
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Wait until <pid>'s watcher has completed a whole poll cycle, or exited first.
# The liveness beacon is touched at the TOP of every poll, so this drops any
# existing beacon, waits for THIS watcher to write a fresh one, then waits for
# that one to advance - and the whole cycle in between is what the caller's
# assertions describe. A fixed sleep would instead let a loaded machine reap the
# watcher before the cycle under test ever ran, passing every silence assertion
# vacuously. 0 if still alive after a completed cycle, 1 if it exited.
wait_poll_cycle() {  # <state> <pid> [limit-ticks]
  local state=$1 pid=$2 limit=${3:-300} beat first now i=0
  beat="$state/.last-watcher-beat"
  rm -f "$beat"
  first=""
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    first=$(file_mtime "$beat")
    [ -n "$first" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    now=$(file_mtime "$beat")
    if [ -n "$now" ] && [ "$now" != "$first" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Give a watcher <count> complete poll cycles to close; 0 if it stayed alive
# through all of them, 1 as soon as one ends with the process gone.
survives_cycles() {  # <state> <pid> <count>
  local state=$1 pid=$2 count=$3 i=0
  while [ "$i" -lt "$count" ]; do
    wait_poll_cycle "$state" "$pid" || return 1
    i=$((i + 1))
  done
  return 0
}

# Start a watcher in the shape the Claude Stop hook starts one: a handling
# successor, whose predecessor's wake is already on its way to the model. This
# is the configuration the captain's machine runs and the one that never
# re-checks its own queue, so every case here uses it.
successor_bg() {  # <state> <fakebin> <out>
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_WATCH_HANDLING_SUCCESSOR=1 \
    "$@" "$WATCH" > "$out" &
}

reap() {
  local rc
  kill "$1" 2>/dev/null || true
  wait_for_exit "$1" 100
  rc=$?
  [ "$rc" -ne 124 ] || fail "watcher pid $1 ignored TERM"
  return 0
}

# Present the queue without acknowledging it, exactly as a drain that the model
# never finished would leave it.
present_only() {  # <state>
  FM_STATE_OVERRIDE="$1" "$DRAIN" >/dev/null 2>&1 || true
}

# Present AND acknowledge, so the rows are consumed and the episode retired.
# The acknowledgement itself is wake-helpers.sh's ack_drain_err, the harness's
# single definition of the WAKE_ACK_REQUIRED contract.
present_and_ack() {  # <state>
  local state=$1 err rc
  err="$state/.test-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || { rm -f "$err"; return 1; }
  ack_drain_err "$state" "$err" >/dev/null 2>&1
  rc=$?
  rm -f "$err"
  return "$rc"
}

# Hold <lock> from a live foreign process until <release-flag> appears, then
# release it cleanly and exit. Sets LOCK_HOLDER_PID. Releasing on a flag rather
# than on a kill keeps these cases about the poll's own bounded acquire and
# never leans on the lock library's stale-owner reclaim. 0 once the lock is
# demonstrably held, 1 if the holder never took it.
hold_lock_bg() {  # <state> <lock> <held-flag> <release-flag>
  local state=$1 lock=$2 held=$3 release=$4 i=0
  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$held" "$release" &
  LOCK_HOLDER_PID=$!
  while [ "$i" -lt 100 ]; do
    [ -e "$held" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  kill "$LOCK_HOLDER_PID" 2>/dev/null || true
  return 1
}

# Let the foreign holder go and wait for its clean release.
release_held_lock() {  # <release-flag>
  : > "$1"
  wait "$LOCK_HOLDER_PID" 2>/dev/null || true
}

# Count this home's own-queue triage diagnostics.
own_queue_diagnostics() {  # <state>
  local n
  n=$(grep -c '^\[.*\] own-queue: ' "$1/.watch-triage.log" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s\n' "$n"
}

# The durable watermark this poll keeps, as the poll itself reads it.
delivered_mark() {  # <state>
  cat "$1/.wake-queue.delivered" 2>/dev/null || true
}

# The sequence the durable queue holds for <key>; the queue record is the
# persisted contract bin/fm-wake-lib.sh owns.
queued_seq_for_key() {  # <state> <key>
  awk -F '\t' -v key="$2" 'NF >= 5 && $4 == key { print $2; exit }' \
    "$1/.wake-queue" 2>/dev/null
}

# Delete every queued row ABOVE <seq> and keep every row at or below it. This
# is the rule bin/fm-wake-drain.sh applies when one actor acknowledges through
# a cutoff: it removes only the rows that actor's eligible snapshot names, so a
# lower-sequence row the other actor still owns survives the acknowledgement.
drop_rows_above() {  # <state> <seq>
  FM_STATE_OVERRIDE="$1" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1"
    cutoff=$2
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    tmp=$(mktemp "$FM_WAKE_QUEUE.case.XXXXXX") || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; exit 1; }
    while IFS= read -r line; do
      seq=$(printf "%s" "$line" | cut -f2)
      case "$seq" in
        ""|*[!0-9]*) printf "%s\n" "$line" >> "$tmp" ;;
        *) [ "$seq" -gt "$cutoff" ] || printf "%s\n" "$line" >> "$tmp" ;;
      esac
    done < "$FM_WAKE_QUEUE"
    chmod 0600 "$tmp" && mv -f "$tmp" "$FM_WAKE_QUEUE" || { rm -f "$tmp"; fm_lock_release "$FM_WAKE_QUEUE_LOCK"; exit 1; }
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$2"
}

# T1: the defect itself. A check row appended while the watcher is parked and
# idle must close the cycle on the watcher's own cadence. Without the own-queue
# poll this watcher polls on forever and the row waits for an unrelated event,
# so this case fails by timing out rather than by a wrong reason.
test_pending_row_closes_the_cycle() {
  local dir state fakebin out pid rc
  dir=$(make_case own-queue-pending)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || fail "the watcher exited before a row was ever appended: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "the watcher produced a wake before any row existed: $(cat "$out")"; }

  append_wake "$state" check "inbox:cap-1" "check: captain inbox note cap-1" \
    || { reap "$pid"; fail "could not append the durable row"; }

  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "a queued, unacknowledged row never closed the watcher cycle; it still waits for an unrelated event"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering a wake"
  grep -q '^check: ' "$out" \
    || fail "the close carried no actionable check reason: $(cat "$out")"
  grep -q "$(printf '\tcheck\tinbox:cap-1\t')" "$state/.wake-queue" \
    || fail "the poll consumed or rewrote the durable row instead of leaving it for the drain"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T1_WAKE_REASON=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T1_QUEUE_ROW=%s\n' "$(tail -1 "$state/.wake-queue")"
  fi
  pass "a queued unacknowledged row closes the watcher cycle on its own cadence"
}

# T2: event-driven only. An empty queue must stay silent through several whole
# cycles. This is what a poll that closed on elapsed time, or on the mere
# existence of the queue file, would fail - the captain rejected anything that
# produces a message with nothing to report.
test_empty_queue_never_closes_the_cycle() {
  local dir state fakebin out pid
  dir=$(make_case own-queue-empty)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  # The queue file exists and is empty, the state a drained home is left in.
  : > "$state/.wake-queue"
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  survives_cycles "$state" "$pid" 4 \
    || fail "an empty queue closed the watcher cycle: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "an empty queue produced a wake: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T2_CYCLES_SILENT=4 QUEUE_BYTES=%s\n' "$(wc -c < "$state/.wake-queue" | tr -d ' ')"
  fi
  reap "$pid"
  pass "an empty queue stays silent across four complete poll cycles"
}

# T3: an acknowledged row is finished work. After the drain consumed its rows
# and retired the episode, a watcher started on that state must stay silent -
# a poll keyed on "a recovery marker exists" or "the queue file exists" would
# wake the captain for work he already handled.
test_acknowledged_row_never_closes_the_cycle() {
  local dir state fakebin out pid marker
  dir=$(make_case own-queue-acked)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  marker="$state/.watcher-down"
  append_wake "$state" check "inbox:cap-2" "check: captain inbox note cap-2" \
    || fail "could not append the durable row"
  present_and_ack "$state" || fail "the drain did not present and acknowledge the row"
  grep -q 'inbox:cap-2' "$state/.wake-queue" 2>/dev/null \
    && fail "the acknowledgement did not consume the row, so this case would not test acknowledgement"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:*) ;;
    *) fail "the acknowledgement did not retire the episode (marker: $(cat "$marker" 2>/dev/null || true))" ;;
  esac

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  survives_cycles "$state" "$pid" 4 \
    || fail "an acknowledged row closed the watcher cycle: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "an acknowledged row produced a wake: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T3_MARKER=%s\n' "$(cat "$marker")"
  fi
  reap "$pid"
  pass "an acknowledged row stays silent across four complete poll cycles"
}

# T4: no re-close loop. After a cycle closes for a row, the row stays queued
# until the model drains and acknowledges it - which happens long after the
# arm has already started the next watcher. That successor must not close again
# for the same work, in any of the three states the row passes through:
# delivered-but-untouched, presented-but-unacknowledged, and acknowledged.
# A poll keyed on "the queue is non-empty" passes T1 and loops forever here.
test_in_flight_row_does_not_reclose() {
  local dir state fakebin out pid rc second
  dir=$(make_case own-queue-inflight)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  second="$dir/out2"
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "the first watcher exited before the row was appended"
  append_wake "$state" check "inbox:cap-3" "check: captain inbox note cap-3" \
    || { reap "$pid"; fail "could not append the durable row"; }
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the row (status $rc): $(cat "$out")"

  # The arm's successor, with the row still queued and unacknowledged.
  successor_bg "$state" "$fakebin" "$second"
  pid=$!
  survives_cycles "$state" "$pid" 4 \
    || fail "the successor re-closed for a row whose wake was already delivered: $(cat "$second")"
  [ ! -s "$second" ] \
    || { reap "$pid"; fail "the successor re-announced an in-flight row: $(cat "$second")"; }

  # The model's drain presents the row but has not acknowledged it yet.
  present_only "$state"
  grep -q 'inbox:cap-3' "$state/.wake-queue" \
    || { reap "$pid"; fail "the presentation consumed the row, so the unacknowledged window is untested"; }
  survives_cycles "$state" "$pid" 3 \
    || fail "the successor closed for a row already presented to the model: $(cat "$second")"
  [ ! -s "$second" ] \
    || { reap "$pid"; fail "a presented, unacknowledged row produced a second wake: $(cat "$second")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T4_FIRST_WAKE=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T4_SUCCESSOR_SILENT_CYCLES=7 MARKER=%s\n' "$(cat "$state/.watcher-down" 2>/dev/null || true)"
  fi
  reap "$pid"
  pass "a row whose wake is already in flight never re-closes a cycle"
}

# T5: a row that arrives DURING a handling turn is new work, not the work being
# handled, and must still close the cycle. This is the captain sending a second
# message while firstmate is mid-turn on his first. A poll that treated any
# handling episode as "already covered" would swallow it.
#
# This is the half of the handling silence that holds, and the reason it differs
# from T11's leftover row is the append itself: fm_wake_append_locked
# (bin/fm-wake-lib.sh) republishes a fresh pending downtime episode, so an
# ARRIVING row re-opens the episode the handling turn had parked. A row that was
# already queued when that turn began re-opens nothing, which is exactly why
# T11's leftover row stays silent while this one does not.
test_row_arriving_during_handling_still_closes() {
  local dir state fakebin out pid rc generation
  dir=$(make_case own-queue-midturn)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  append_wake "$state" check "inbox:cap-4" "check: captain inbox note cap-4" \
    || fail "could not append the first durable row"
  generation=$(recovery_marker_generation "$state/.watcher-down")
  [ -n "$generation" ] || fail "the append did not open a recovery episode"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2/.watcher-down" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$generation" \
    || fail "could not put the episode into handling"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  survives_cycles "$state" "$pid" 3 \
    || fail "the watcher closed for the row the handling turn already owns: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "a row already in handling produced a wake: $(cat "$out")"; }

  append_wake "$state" check "inbox:cap-5" "check: captain inbox note cap-5" \
    || { reap "$pid"; fail "could not append the second durable row"; }
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "a row that arrived during a handling turn never closed the cycle"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering a wake"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T5_WAKE_REASON=%s\n' "$(tr '\n' ' ' < "$out")"
  fi
  pass "a row appended during a handling turn still closes the cycle"
}

# T6: unattended degradation. The watcher runs for hours, so a recovery marker
# this poll cannot read must leave the cycle polling with one diagnostic, never
# wedge it, exit it, or repeat the diagnostic every second.
test_unreadable_marker_degrades_with_one_diagnostic() {
  local dir state fakebin out pid rc marker diagnostics
  dir=$(make_case own-queue-unreadable)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  marker="$state/.watcher-down"
  # Let a first cycle deliver the row, so the watcher under test starts on a
  # queue that is non-empty but already covered - the state a long-running
  # watcher actually sits in, and the only one where a bad marker is reached.
  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "the first watcher exited before the row was appended"
  append_wake "$state" check "inbox:cap-6" "check: captain inbox note cap-6" \
    || { reap "$pid"; fail "could not append the durable row"; }
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the row (status $rc)"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || fail "the watcher exited before the marker was corrupted: $(cat "$out")"
  printf 'not-a-recovery-token\n' > "$marker"
  survives_cycles "$state" "$pid" 4 \
    || fail "an unreadable recovery marker ended the watcher cycle: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "an unreadable marker produced a wake: $(cat "$out")"; }
  diagnostics=$(own_queue_diagnostics "$state")
  [ "$diagnostics" -ge 1 ] \
    || { reap "$pid"; fail "the unreadable marker was swallowed without a diagnostic"; }
  [ "$diagnostics" -le 2 ] \
    || { reap "$pid"; fail "the diagnostic repeated on every poll ($diagnostics lines across four cycles)"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T6_DIAGNOSTICS=%s LINE=%s\n' "$diagnostics" \
      "$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)"
  fi
  reap "$pid"
  pass "an unreadable recovery marker degrades to polling with one diagnostic"
}

# T10: a queue that exists but cannot be read is not a drained one. Reading
# "no rows" from a failed read would make an unreadable queue silent forever -
# the one degradation that looks exactly like the healthy quiet state, and so
# the one that must say so. The mode change here is the state-volume permission
# fault the watcher actually meets; what it proves is that the poll decides the
# read by its failure, not by the zero rows the failed read printed.
test_unreadable_queue_degrades_with_one_diagnostic() {
  local dir state fakebin out pid rc diagnostics queue
  dir=$(make_case own-queue-unreadable-queue)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  queue="$state/.wake-queue"
  # As in T6: a first cycle delivers the row, so the watcher under test sits on
  # a non-empty, already-covered queue - the state where the head is read.
  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "the first watcher exited before the row was appended"
  append_wake "$state" check "inbox:cap-11" "check: captain inbox note cap-11" \
    || { reap "$pid"; fail "could not append the durable row"; }
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the row (status $rc)"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || fail "the watcher exited before the queue was made unreadable: $(cat "$out")"
  chmod 000 "$queue" || { reap "$pid"; fail "could not make the queue unreadable"; }
  # One measured condition decides whether this case can run at all: root, a
  # filesystem that ignores modes (a WSL DrvFs TMPDIR), or CAP_DAC_READ_SEARCH
  # all leave the queue readable, and none of those is a watcher defect.
  if [ -r "$queue" ]; then
    chmod 600 "$queue"
    reap "$pid"
    pass "a queue that cannot be read degrades to polling with one diagnostic (skipped: this process can still read a mode 000 queue)"
    return 0
  fi
  survives_cycles "$state" "$pid" 4 \
    || { chmod 600 "$queue"; fail "an unreadable queue ended the watcher cycle: $(cat "$out")"; }
  [ ! -s "$out" ] \
    || { chmod 600 "$queue"; reap "$pid"; fail "an unreadable queue produced a wake: $(cat "$out")"; }
  diagnostics=$(own_queue_diagnostics "$state")
  [ "$diagnostics" -eq 1 ] \
    || { chmod 600 "$queue"; reap "$pid"; fail "an unreadable queue logged $diagnostics diagnostics across four cycles instead of one"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T10_DIAGNOSTICS=%s LINE=%s\n' "$diagnostics" \
      "$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)"
  fi
  chmod 600 "$queue"
  reap "$pid"
  pass "a queue that cannot be read degrades to polling with one diagnostic"
}

# T12: a wake whose delivery write FAILED must not leave its row recorded as
# covered. The watcher's stdout is a plain file (bin/fm-watch-arm.sh) or an
# operator's terminal, so ENOSPC, EDQUOT, EIO or a closed terminal makes
# wake()'s write fail; wake() then exits without setting FM_WATCH_DELIVERED_REASON
# (bin/fm-push-transition-lib.sh), which is the repo's own record of a delivery
# that happened. /dev/full reproduces that write failure exactly.
#
# What this catches: a row permanently marked covered by a close that never
# delivered it. Every later cycle would read head == delivered and stay silent,
# so the captain's message would wait for an unrelated close - the unbounded
# wait this whole change exists to remove, reached through its own bookkeeping.
test_failed_delivery_leaves_the_row_uncovered() {
  local dir state fakebin out pid rc mark
  if [ ! -c /dev/full ]; then
    pass "a wake whose write failed leaves its row uncovered (skipped: no /dev/full to fail the delivery write)"
    return 0
  fi
  dir=$(make_case own-queue-undelivered)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  append_wake "$state" check "inbox:cap-14" "check: captain inbox note cap-14" \
    || fail "could not append the durable row"

  # Every write this watcher makes to its wake surface fails with ENOSPC. Its
  # stderr is captured so the shell's own write diagnostic is evidence the
  # delivery really was attempted and really did fail.
  { successor_bg "$state" "$fakebin" /dev/full; } 2> "$dir/err"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] || fail "the watcher never attempted to deliver the queued row"
  [ "$rc" -ne 0 ] \
    || fail "the watcher reported a clean delivery although its wake surface could not be written"
  [ -s "$dir/err" ] \
    || fail "the wake surface accepted the write, so this case would not test a failed delivery"
  mark=$(delivered_mark "$state")
  [ -z "$mark" ] \
    || fail "a row that was never delivered was recorded as covered (watermark $mark)"
  grep -q 'inbox:cap-14' "$state/.wake-queue" \
    || fail "the undelivered row was consumed from the durable queue"

  # The same row, once a successor can write its wake surface.
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "the row was never delivered after the wake surface became writable"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering the row"
  grep -q '^check: ' "$out" \
    || fail "the close carried no actionable check reason: $(cat "$out")"
  mark=$(delivered_mark "$state")
  [ -n "$mark" ] \
    || fail "the delivery that did happen recorded no watermark, so the successor would re-deliver it"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T12_MARK_AFTER_DELIVERED=%s WAKE=%s\n' "$mark" "$(tr '\n' ' ' < "$out")"
  fi
  pass "a wake whose write failed leaves its row uncovered for the next cycle"
}

# T13: a watermark that can NEVER be written must say so. own_queue_mark_delivered
# refuses permanently when the mark is present as a directory or a symlink, and
# equally when the state directory is unwritable or full. The delivered close is
# the only writer, so each watcher generation then delivers the same row, exits,
# fails to record it, and the next generation delivers it again.
#
# What this catches: that repeat happening in silence, with nothing naming the
# cause. The captain's standing constraint is that no unnecessary messages are
# produced, so an unexplained wake at every turn end is exactly what he would
# otherwise have to diagnose by hand. A directory is used rather than a mode
# change so the case is honest as root and on filesystems that ignore modes.
#
# The row must also still be DELIVERED rather than lost: a watermark that cannot
# be written is a duplicate-wake problem, never a dropped-row one.
test_unwritable_watermark_names_itself_once_per_generation() {
  local dir state fakebin pid rc mark
  dir=$(make_case own-queue-unwritable-mark)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mark="$state/.wake-queue.delivered"
  mkdir "$mark" || fail "could not make the watermark permanently unwritable"
  append_wake "$state" check "inbox:cap-15" "check: captain inbox note cap-15" \
    || fail "could not append the durable row"

  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] || fail "the row was never delivered when the watermark could not be written"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering the row"
  grep -q '^check: ' "$dir/first.out" \
    || fail "the close carried no actionable check reason: $(cat "$dir/first.out")"
  [ -d "$mark" ] || fail "the close replaced the unwritable watermark, so it was never unwritable"
  [ "$(own_queue_diagnostics "$state")" -eq 1 ] \
    || fail "the first generation left $(own_queue_diagnostics "$state") diagnostics instead of naming the cause once"

  # The documented consequence: the same row returns once per generation, and
  # each generation names the cause exactly once rather than staying silent.
  successor_bg "$state" "$fakebin" "$dir/second.out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] || fail "the second generation did not re-deliver the row the watermark never covered"
  [ "$rc" -eq 0 ] || fail "the second watcher closed with status $rc"
  [ "$(own_queue_diagnostics "$state")" -eq 2 ] \
    || fail "two generations left $(own_queue_diagnostics "$state") diagnostics instead of one each"
  grep -q 'inbox:cap-15' "$state/.wake-queue" \
    || fail "the row was consumed rather than left queued for the drain"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T13_DIAGNOSTICS=%s LINE=%s\n' "$(own_queue_diagnostics "$state")" \
      "$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)"
  fi
  pass "a watermark that can never be written names itself once per generation and still delivers"
}

# T14: a healthy home with no wake queue at all must stay out of the triage log.
# Most closes are not this poll's: a rearm-resurface close appends no row, so on
# a home that has never had one there is no state/.wake-queue for the delivered
# close to read. The reader reports that missing file as a failed read, exactly
# as it must - emptiness is read from the file, never from the zero rows a
# failed read printed - so the close has to tell "nothing to record" apart from
# "could not record it" before it names any cause.
#
# What this catches: a delivered close logging "the delivered-sequence record
# could not be written" on a home where nothing was wrong and nothing was owed,
# which would send an operator hunting a write failure that never happened.
test_close_without_a_queue_names_no_cause() {
  local dir state fakebin out pid rc
  dir=$(make_case own-queue-no-queue-file)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  [ ! -e "$state/.wake-queue" ] \
    || fail "the fixture already has a wake queue, so this case would not test a home without one"
  # An open downtime episode, so this watcher closes through the recovery owner
  # rather than through the own-queue poll - a close that appends nothing.
  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1"
    fm_recovery_marker_publish "$2/.watcher-down" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" \
    || fail "could not open the recovery episode"

  # Not a handling successor: that shape returns from resurface_after_downtime
  # without ever announcing, and this case needs the announcing close.
  successor_bg "$state" "$fakebin" "$out" env FM_WATCH_HANDLING_SUCCESSOR=0
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] || fail "the watcher never closed for the open recovery episode: $(cat "$out")"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of announcing: $(cat "$out")"
  grep -q 'rearm-resurface' "$out" \
    || fail "the close did not come from the recovery owner, so it may have appended a row: $(cat "$out")"
  [ ! -e "$state/.wake-queue" ] \
    || fail "the close appended a row, so this case no longer tests a home without a queue"
  [ "$(own_queue_diagnostics "$state")" -eq 0 ] \
    || fail "a healthy home with nothing to record logged $(own_queue_diagnostics "$state") own-queue diagnostics: $(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T14_WAKE=%s TRIAGE=%s\n' "$(tr '\n' ' ' < "$out")" \
      "$(tr '\n' ' ' < "$state/.watch-triage.log" 2>/dev/null)"
  fi
  pass "a delivered close on a home with no wake queue names no cause"
}

# T15: the delivered close reports for itself. Its three degradation causes are
# the same faults the poll can hit, but they reach an operator as a different
# consequence and must never be swallowed by the poll's own report: the close
# runs once per watcher process, so a cause tag shared with the tick can only
# lose a line, never save one.
#
# The fault here is an unreadable queue, hit first by a tick (which skips and
# says so) and then by the delivered close of the same process (which could not
# record a wake it DID deliver). The delivery itself comes from the recovery
# owner - a corrupted marker - so it needs neither a readable queue nor a row.
#
# What this catches: the close's report latched away by the tick's, leaving the
# watermark unwritten with nothing naming why. The triage log is the operator's
# diagnostic surface, so the case also asserts the close line reports a wake it
# DID deliver but could not record, rather than the tick's skip-and-retry. Each
# close cause names its own outcome from there - a lost lock or an unwritable
# mark repeat next generation, an unreadable queue does not - so the assertion
# is on what both lines must always distinguish, not on one cause's wording.
test_close_diagnostic_is_not_swallowed_by_the_tick() {
  local dir state fakebin out pid rc marker queue close_line tick_line generation
  dir=$(make_case own-queue-close-latch)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  marker="$state/.watcher-down"
  queue="$state/.wake-queue"
  append_wake "$state" check "inbox:cap-16" "check: captain inbox note cap-16" \
    || fail "could not append the durable row"
  generation=$(recovery_marker_generation "$marker")
  [ -n "$generation" ] || fail "the append did not open a recovery episode"
  # A handling episode makes the recovery owner wait, so the tick runs first.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2/.watcher-down" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$generation" \
    || fail "could not put the episode into handling"
  chmod 000 "$queue" || fail "could not make the queue unreadable"
  if [ -r "$queue" ]; then
    chmod 600 "$queue"
    pass "the close's own diagnostic is never swallowed by the tick's (skipped: this process can still read a mode 000 queue)"
    return 0
  fi

  # Not a handling successor: this case needs the recovery owner's close.
  successor_bg "$state" "$fakebin" "$out" env FM_WATCH_HANDLING_SUCCESSOR=0
  pid=$!
  survives_cycles "$state" "$pid" 2 \
    || { chmod 600 "$queue"; fail "the watcher closed before the tick met the unreadable queue: $(cat "$out")"; }
  [ "$(own_queue_diagnostics "$state")" -eq 1 ] \
    || { chmod 600 "$queue"; reap "$pid"; fail "the tick left $(own_queue_diagnostics "$state") diagnostics instead of naming the unreadable queue once"; }

  # Corrupting the marker makes the recovery owner announce, so this process
  # reaches a DELIVERED close while the same queue fault is still in place.
  printf 'not-a-recovery-token\n' > "$marker"
  wait_for_exit "$pid" 200
  rc=$?
  chmod 600 "$queue"
  [ "$rc" -ne 124 ] || fail "the watcher never closed for the corrupted marker: $(cat "$out")"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of announcing: $(cat "$out")"
  grep -q 'rearm-resurface' "$out" \
    || fail "the close did not come from the recovery owner: $(cat "$out")"

  [ "$(own_queue_diagnostics "$state")" -eq 2 ] \
    || fail "the delivered close added $(( $(own_queue_diagnostics "$state") - 1 )) diagnostics instead of its own: $(tr '\n' ' ' < "$state/.watch-triage.log")"
  close_line=$(grep 'own-queue: ' "$state/.watch-triage.log" | tail -1)
  tick_line=$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)
  case "$close_line" in
    *"the delivered wake could not be recorded"*) ;;
    *) fail "the close's diagnostic does not name the wake it delivered but could not record: $close_line" ;;
  esac
  case "$close_line" in
    *"this tick skipped"*) fail "the close reported the tick's skip consequence: $close_line" ;;
  esac
  case "$tick_line" in
    *"this tick skipped"*) ;;
    *) fail "the tick's diagnostic does not name its own skip: $tick_line" ;;
  esac
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T15_TICK=%s\nT15_CLOSE=%s\n' "$tick_line" "$close_line"
  fi
  pass "the close's own diagnostic is never swallowed by the tick's"
}

# T16: a lost sequence counter must not silence the backlog behind it.
#
# state/.wake-queue.seq is written by truncate-then-write, so a kill or power
# loss in that window leaves it empty while the queue keeps its rows. Deriving
# the next sequence from that counter alone would restart at 1 underneath rows
# 1..N that are still queued, so the head - the highest queued sequence - would
# not move, the watermark would still equal it, and the poll would read the new
# row as covered. The oracle is the queue record's own contract, which every
# reader relies on: a sequence is a frontier, so an append must never mint one
# at or below a row already queued.
#
# What this catches: exactly the unbounded wait this change exists to remove, at
# its worst scale - old-head-many captain notes silenced, not one. The case
# appends several rows after the loss for that reason; a single-append case
# would pass against a defect that swallows the next N.
test_lost_sequence_counter_does_not_silence_the_backlog() {
  local dir state fakebin out pid rc head mark s1 s2 s3 n
  dir=$(make_case own-queue-lost-seq)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  for n in 20 21 22 23 24; do
    append_wake "$state" check "inbox:cap-$n" "check: captain inbox note cap-$n" \
      || fail "could not append the backlog row cap-$n"
  done
  head=$(queued_seq_for_key "$state" "inbox:cap-24")
  [ -n "$head" ] && [ "$head" -ge 5 ] \
    || fail "the fixture did not build a backlog with a head above 4 (head $head)"

  # One close covers the whole backlog, leaving the watermark at its head.
  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the backlog (status $rc)"
  mark=$(delivered_mark "$state")
  [ "$mark" = "$head" ] \
    || fail "the close left the watermark at $mark instead of the backlog head $head"
  grep -q 'inbox:cap-20' "$state/.wake-queue" \
    || fail "the backlog was consumed, so nothing is left for a restarted sequence to hide behind"

  # The counter is lost; the rows it numbered are still queued.
  : > "$state/.wake-queue.seq"
  append_wake "$state" check "inbox:cap-25" "check: captain inbox note cap-25" \
    || fail "could not append the first row after the counter was lost"
  append_wake "$state" check "inbox:cap-26" "check: captain inbox note cap-26" \
    || fail "could not append the second row after the counter was lost"
  append_wake "$state" check "inbox:cap-27" "check: captain inbox note cap-27" \
    || fail "could not append the third row after the counter was lost"
  s1=$(queued_seq_for_key "$state" "inbox:cap-25")
  s2=$(queued_seq_for_key "$state" "inbox:cap-26")
  s3=$(queued_seq_for_key "$state" "inbox:cap-27")
  [ -n "$s1" ] && [ "$s1" -gt "$head" ] \
    || fail "the first append after the lost counter took sequence $s1, at or below the queued head $head"
  [ "$s2" -gt "$s1" ] && [ "$s3" -gt "$s2" ] \
    || fail "sequences after the lost counter did not keep climbing ($s1, $s2, $s3)"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "rows appended after a lost sequence counter were silenced behind the backlog"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering: $(cat "$out")"
  grep -q '^check: ' "$out" \
    || fail "the close carried no actionable check reason: $(cat "$out")"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T16_HEAD=%s MARK=%s AFTER_LOSS=%s,%s,%s WAKE=%s\n' \
      "$head" "$mark" "$s1" "$s2" "$s3" "$(tr '\n' ' ' < "$out")"
  fi
  pass "rows appended after a lost sequence counter are not silenced behind the backlog"
}

# T17: the ordinary path is unchanged, and the queued head never drags a
# sequence DOWN. After a drain acknowledges every row the queue is empty, so a
# derivation that took the head alone would restart at 1 and collide with the
# sequences the acknowledged rows used; the counter must still win. This is the
# guard that the backlog rule above did not buy its property by regressing the
# ordinary append, which is every append on a healthy home.
test_drained_queue_keeps_the_counter_sequence() {
  local dir state fakebin out pid rc first second
  dir=$(make_case own-queue-drained-seq)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  append_wake "$state" check "inbox:cap-30" "check: captain inbox note cap-30" \
    || fail "could not append the first row"
  first=$(queued_seq_for_key "$state" "inbox:cap-30")
  [ -n "$first" ] || fail "the first append recorded no sequence"
  present_and_ack "$state" || fail "the drain did not present and acknowledge the row"
  [ ! -s "$state/.wake-queue" ] \
    || fail "the acknowledgement left rows queued, so this case would not test a drained queue"

  append_wake "$state" check "inbox:cap-31" "check: captain inbox note cap-31" \
    || fail "could not append after the drain"
  second=$(queued_seq_for_key "$state" "inbox:cap-31")
  [ -n "$second" ] && [ "$second" -gt "$first" ] \
    || fail "an append onto a drained queue reused or lowered a sequence ($first then $second)"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] || fail "the row appended onto a drained queue was never delivered"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering: $(cat "$out")"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T17_FIRST=%s SECOND=%s WAKE=%s\n' "$first" "$second" "$(tr '\n' ' ' < "$out")"
  fi
  pass "an append onto a drained queue keeps climbing from the counter"
}

# T11: a KNOWN, UNREMEDIED GAP, pinned as it actually behaves rather than as the
# watermark rule alone would suggest.
#
# Acknowledgement is per-actor: bin/fm-wake-drain.sh deletes only the rows the
# acking actor's eligible snapshot names, so attended a main-owned check row
# lingers under a watermark a higher branch-claimed row already set. The head is
# the HIGHEST queued sequence, so once that higher row is consumed the head
# falls BELOW the watermark - the comparison the poll would close on.
#
# It never reaches that comparison. The drain parks the recovery marker at
# *:handling:<gen> on every presentation (bin/fm-wake-drain.sh), and the episode
# is retired only by an acknowledgement that empties the queue, so a leftover
# row leaves the marker in handling and own_wake_queue_tick takes its handling
# early return first. The leftover row therefore waits for the next unrelated
# close - the pre-change wait, in attended posture with a live branch actor.
#
# So this case asserts NO delivery. That is the measured behaviour, not the
# desired one. WHEN THE REMEDY IS AUTHORIZED, INVERT THESE ASSERTIONS to assert
# delivery and re-anchoring; the case exists so the gap can be neither closed
# nor forgotten in silence. The fixture drives a real drain presentation on
# purpose: deleting the higher row without it would leave a marker state the
# real acknowledgement path never produces, and would pass either way.
#
# The captain's own case is unaffected and stays green in the second half here
# and in T5: a row APPENDED while the marker is parked republishes a fresh
# pending episode, so it is delivered. An arriving row re-opens the episode; an
# already-queued leftover row does not.
test_per_actor_leftover_row_is_not_delivered_while_handling() {
  local dir state fakebin out pid rc lingering higher token
  dir=$(make_case own-queue-peer-ack)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  append_wake "$state" check "inbox:cap-12" "check: captain inbox note cap-12" \
    || fail "could not append the main-owned check row"
  append_wake "$state" signal "cap-task.status" "signal: cap-task reported" \
    || fail "could not append the branch-claimable signal row"
  lingering=$(queued_seq_for_key "$state" "inbox:cap-12")
  higher=$(queued_seq_for_key "$state" "cap-task.status")
  [ -n "$lingering" ] && [ -n "$higher" ] && [ "$higher" -gt "$lingering" ] \
    || fail "the fixture did not produce a lingering row below a higher one ($lingering, $higher)"

  # A close covers the whole queue, so the watermark lands on the higher row.
  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the queued rows (status $rc): $(cat "$dir/first.out")"
  [ "$(delivered_mark "$state")" = "$higher" ] \
    || fail "the close left the watermark at $(delivered_mark "$state") instead of the queue head $higher"

  # The real drain presents the rows, which is what parks the episode in
  # handling. Without this the case would test a marker state no ack produces.
  present_only "$state"
  token=$(cat "$state/.watcher-down" 2>/dev/null || true)
  case "$token" in
    *:handling:*) ;;
    *) fail "the drain presentation did not park the episode in handling (marker: $token)" ;;
  esac

  # That actor consumes only its own granted row; the main-owned row stays.
  drop_rows_above "$state" "$lingering" || fail "could not consume the higher row"
  grep -q 'inbox:cap-12' "$state/.wake-queue" \
    || fail "the per-actor consumption removed the lingering row, so there is nothing left behind"
  grep -q 'cap-task.status' "$state/.wake-queue" \
    && fail "the per-actor consumption left the higher row queued, so the head never falls below the watermark"
  [ "$(delivered_mark "$state")" = "$higher" ] \
    || fail "the consumption moved the watermark itself, so the head no longer falls below it"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  survives_cycles "$state" "$pid" 4 \
    || fail "the watcher closed for a leftover row its handling marker covers: $(cat "$out")"
  [ ! -s "$out" ] \
    || { reap "$pid"; fail "GAP CLOSED: the leftover row was delivered. Invert this case to assert delivery: $(cat "$out")"; }
  grep -q 'inbox:cap-12' "$state/.wake-queue" \
    || { reap "$pid"; fail "the silent poll consumed the leftover row"; }
  [ "$(delivered_mark "$state")" = "$higher" ] \
    || { reap "$pid"; fail "the silent poll moved the watermark to $(delivered_mark "$state")"; }

  # The captain's case is unaffected: an arriving row republishes the episode.
  append_wake "$state" check "inbox:cap-13" "check: captain inbox note cap-13" \
    || { reap "$pid"; fail "could not append the arriving row"; }
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "a row appended while the marker was parked in handling was never delivered"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering the arriving row"
  grep -q '^check: ' "$out" \
    || fail "the close carried no actionable check reason: $(cat "$out")"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T11_LINGERING=%s HIGHER=%s MARKER=%s MARK=%s WAKE=%s\n' \
      "$lingering" "$higher" "$token" "$(delivered_mark "$state")" "$(tr '\n' ' ' < "$out")"
  fi
  pass "a per-actor leftover row stays undelivered while the marker is in handling, but an arriving row is delivered"
}

# T7: a cycle that closes for an event the WATCHER itself observed also covers
# the row it enqueued for that event. Without this the poll re-delivers every
# ordinary signal wake one cycle later, which is how the supervision host's
# pass-through lost its successor watcher during validation: the successor saw
# the predecessor's own row and closed again for work already on its way.
test_self_enqueued_signal_is_not_redelivered() {
  local dir state fakebin out second pid rc i
  dir=$(make_case own-queue-self-enqueued)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  second="$dir/out2"
  : > "$state/crew.meta"
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "the watcher exited before the crew event"
  printf 'done: crew finished its task\n' >> "$state/crew.status"
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -eq 0 ] || fail "the watcher did not surface the crew event (status $rc): $(cat "$out")"
  grep -q '^signal:' "$out" \
    || fail "the close did not carry the crew signal, so this case would not test a self-enqueued row: $(cat "$out")"
  grep -q "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" \
    || fail "the watcher enqueued no durable row for its own event"

  successor_bg "$state" "$fakebin" "$second"
  pid=$!
  survives_cycles "$state" "$pid" 4 \
    || fail "the successor re-delivered the predecessor's own signal row: $(cat "$second")"
  [ ! -s "$second" ] \
    || { reap "$pid"; fail "an ordinary signal wake was re-delivered one cycle later: $(cat "$second")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T7_FIRST_CLOSE=%s DELIVERED_MARK=%s QUEUE_HEAD=%s\n' \
      "$(tr '\n' ' ' < "$out")" "$(cat "$state/.wake-queue.delivered" 2>/dev/null)" \
      "$(awk -F '\t' 'NF >= 5 { h = $2 } END { print h }' "$state/.wake-queue")"
  fi
  reap "$pid"
  pass "a row the watcher enqueued for its own close is never re-delivered"
}

# T8: a queue lock a live foreign process still holds must time the poll's own
# acquire out, not park the cycle inside it. An unattended watcher that blocks
# here stops scanning signals, stale panes and checks entirely - the wedge this
# poll must never introduce - so the case asserts whole poll cycles keep
# completing, that the cause is said once rather than once per second, that the
# holder's lock is left alone, and that the poll resumes ordinary delivery as
# soon as the lock is free.
test_held_queue_lock_degrades_then_recovers() {
  local dir state fakebin out pid rc diagnostics held_pid
  dir=$(make_case own-queue-queue-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  # An empty queue, so the only acquirer of this lock in the cycles under test
  # is the own-queue poll itself: procevent_surface_queued, the other poll that
  # takes it, returns before acquiring when the queue is empty.
  : > "$state/.wake-queue"
  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  # The holder takes the lock only once the watcher is IN its poll loop. A
  # watcher still arming takes this lock unbounded in its recovery arm-check,
  # which is the pre-poll path this poll must not be confused with.
  wait_poll_cycle "$state" "$pid" || fail "the watcher exited before it reached its poll loop: $(cat "$out")"
  hold_lock_bg "$state" "$state/.wake-queue.lock" "$dir/held" "$dir/release" \
    || { reap "$pid"; fail "the foreign holder never took the queue lock"; }
  held_pid=$LOCK_HOLDER_PID

  survives_cycles "$state" "$pid" 3 \
    || { release_held_lock "$dir/release"; fail "the watcher blocked inside the tick on a foreign-held queue lock: $(cat "$out")"; }
  [ ! -s "$out" ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "a skipped tick produced a wake: $(cat "$out")"; }
  diagnostics=$(own_queue_diagnostics "$state")
  [ "$diagnostics" -eq 1 ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "the queue-lock cause logged $diagnostics lines across three cycles instead of one"; }
  [ "$(cat "$state/.wake-queue.lock/pid" 2>/dev/null || true)" = "$held_pid" ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "the poll took or broke the foreign holder's lock"; }

  release_held_lock "$dir/release"
  append_wake "$state" check "inbox:cap-8" "check: captain inbox note cap-8" \
    || { reap "$pid"; fail "could not append the durable row once the lock was free"; }
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "the poll never resumed delivering after its acquire had timed out"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering a wake"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T8_DIAGNOSTIC=%s WAKE=%s\n' \
      "$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)" "$(tr '\n' ' ' < "$out")"
  fi
  pass "a foreign-held queue lock degrades the poll for one diagnostic and recovers"
}

# T9: the same for the recovery marker lock, which this poll takes underneath
# the queue lock - and with a row already in the queue, so the case also pins
# that giving up on a tick touches nothing: the row stays queued for the drain
# and the watermark stays where the delivered close left it.
test_held_marker_lock_degrades_without_touching_the_queue() {
  local dir state fakebin out pid rc diagnostics mark
  dir=$(make_case own-queue-marker-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/out"
  # A first cycle delivers a row, so the watcher under test starts on a
  # non-empty queue - the only state in which the marker is read at all.
  successor_bg "$state" "$fakebin" "$dir/first.out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "the first watcher exited before the row was appended"
  append_wake "$state" check "inbox:cap-9" "check: captain inbox note cap-9" \
    || { reap "$pid"; fail "could not append the durable row"; }
  wait_for_exit "$pid" 100
  rc=$?
  [ "$rc" -eq 0 ] || fail "the first watcher did not deliver the row (status $rc)"
  mark=$(cat "$state/.wake-queue.delivered" 2>/dev/null || true)
  [ -n "$mark" ] || fail "the delivered close recorded no watermark, so a skip could not be told from one"

  successor_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || fail "the watcher exited before it reached its poll loop: $(cat "$out")"
  hold_lock_bg "$state" "$state/.watcher-down.lock" "$dir/held" "$dir/release" \
    || { reap "$pid"; fail "the foreign holder never took the recovery marker lock"; }

  survives_cycles "$state" "$pid" 3 \
    || { release_held_lock "$dir/release"; fail "the watcher blocked inside the tick on a foreign-held marker lock: $(cat "$out")"; }
  [ ! -s "$out" ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "a tick that could not read the marker produced a wake: $(cat "$out")"; }
  diagnostics=$(own_queue_diagnostics "$state")
  [ "$diagnostics" -eq 1 ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "the marker-lock cause logged $diagnostics lines across three cycles instead of one"; }
  grep -q 'inbox:cap-9' "$state/.wake-queue" \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "the skipped tick consumed the queued row"; }
  [ "$(cat "$state/.wake-queue.delivered" 2>/dev/null || true)" = "$mark" ] \
    || { release_held_lock "$dir/release"; reap "$pid"; fail "the skipped tick moved the watermark it never read the marker for"; }

  # Once the marker is readable again the poll must deliver the next row, not
  # stay latched on the cause it already reported.
  release_held_lock "$dir/release"
  append_wake "$state" check "inbox:cap-10" "check: captain inbox note cap-10" \
    || { reap "$pid"; fail "could not append the durable row once the lock was free"; }
  wait_for_exit "$pid" 200
  rc=$?
  [ "$rc" -ne 124 ] \
    || fail "the poll never resumed delivering after its marker acquire had timed out"
  [ "$rc" -eq 0 ] || fail "the watcher closed with status $rc instead of delivering a wake"
  grep -q "$(printf '\tcheck\tinbox:cap-9\t')" "$state/.wake-queue" \
    || fail "the poll consumed or rewrote a durable row instead of leaving it for the drain"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T9_DIAGNOSTIC=%s MARK=%s WAKE=%s\n' \
      "$(grep 'own-queue: ' "$state/.watch-triage.log" | head -1)" "$mark" "$(tr '\n' ' ' < "$out")"
  fi
  pass "a foreign-held marker lock skips the tick without touching the queue or watermark"
}

test_pending_row_closes_the_cycle
test_empty_queue_never_closes_the_cycle
test_acknowledged_row_never_closes_the_cycle
test_in_flight_row_does_not_reclose
test_row_arriving_during_handling_still_closes
test_unreadable_marker_degrades_with_one_diagnostic
test_unreadable_queue_degrades_with_one_diagnostic
test_per_actor_leftover_row_is_not_delivered_while_handling
test_failed_delivery_leaves_the_row_uncovered
test_unwritable_watermark_names_itself_once_per_generation
test_close_without_a_queue_names_no_cause
test_close_diagnostic_is_not_swallowed_by_the_tick
test_lost_sequence_counter_does_not_silence_the_backlog
test_drained_queue_keeps_the_counter_sequence
test_self_enqueued_signal_is_not_redelivered
test_held_queue_lock_degrades_then_recovers
test_held_marker_lock_degrades_without_touching_the_queue
