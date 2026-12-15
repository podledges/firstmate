#!/usr/bin/env bash
# fm-light-alert-tick.sh - the conditions that ring the room's lamps.
#
# bin/fm-light-alert.sh owns the SIGNAL: one pulse, for any caller, restored
# exactly. This file owns only WHEN to call it. It decides whether a condition
# holds, rate-limits it, and passes the event's reason through; it knows nothing
# about lamps. A new alert is a new condition function plus a config stanza
# here, never a change to the pulse. docs/light-alert.md is the operator
# reference.
#
# WHY IT EXISTS: a chat message is not a signal when nobody is reading chat.
# Two workers sat frozen on approval dialogs for hours while the escalation
# waited in a pane the captain was not looking at.
#
# USAGE
#   fm-light-alert-tick.sh tick     evaluate every enabled condition once and
#                                   pulse for each that holds and is due; the
#                                   watcher runs this detached every poll
#   fm-light-alert-tick.sh status   print each condition's settings, whether it
#                                   holds right now, and when it last fired;
#                                   never pulses
#
# CONDITIONS (each has <name>_enabled, <name>_event, <name>_interval_secs):
#
#   pane_blocked (event defaults to `pane-blocked`)
#     A worker is stuck behind an on-screen dialog only the captain can answer.
#     This is the case firstmate CANNOT recover itself: bin/fm-control.sh
#     refuses every lifecycle verb with safety=composer-pending, and the key
#     plane cannot choose a dialog option. A pane counts when ALL of:
#       1. its agent is alive (a dead endpoint is recoverable by relaunch);
#       2. the shared input guard (fm_backend_input_guard_state) refuses input
#          with a composer verdict - the family of verdicts that makes
#          fm-control refuse. It also means the captain is not looking at the
#          pane, because a focused pane answers `focused` first and an
#          unreadable focus answers `focus-unknown`. Which composer verdict a
#          real dialog earns depends on where the harness parks the cursor
#          (pending, pending-unproven, or unknown, all observed), so with
#          dialog evidence any of them counts; without it only the exact
#          `composer-pending` does, because a bare `unknown` is also what an
#          ordinary working pane reads;
#       3. the pane has not changed for dwell_secs, read from the watcher's own
#          pane-hash marker (state/.hash-<window-key>), whose mtime is the last
#          time the normalized pane content changed. A working pane's spinner or
#          timer keeps moving; a dialog does not. This separates stuck from busy
#          and matters because a wedged pane was seen still reporting busy;
#       4. when require_dialog=1 (default) the pane shows DIALOG evidence, not a
#          typed draft: a dialog bin/fm-composer-lib.sh names, a launch-prompt
#          signature from bin/fm-busy-lib.sh, or a selected numbered option
#          beside a confirm/cancel footer. Any one carries a positive.
#     AN OPEN DECISION IS NEVER THIS CONDITION. A worker parked on a question
#     firstmate can ask and the captain can answer later is normal queued work:
#     its composer is empty, so it never reaches rule 2. That is the line
#     between "firstmate cannot progress without the captain physically
#     intervening" and "a question is outstanding".
#
#   fleet_idle (event defaults to `fleet-idle`)
#     Work is outstanding but nobody is doing it. "Useful work" is measured, not
#     felt: a live ship or scout worker is PROGRESSING when its crew state
#     (bin/fm-crew-state.sh, the authoritative read) is `working` AND either its
#     source is a no-mistakes run-step or its pane has changed within
#     window_secs. Pane-only busy with a frozen pane is not progress, because a
#     wedged harness reports busy while doing nothing; it counts as STALLED.
#     The fleet is idle when no worker has progressed for window_secs AND at
#     least one IN-FLIGHT backlog item that has a dispatched worker is STALLED:
#     its crew state is blocked, failed, or unknown, or it reads busy from the pane
#     alone with a pane unchanged for window_secs (pre-empted, out of quota,
#     dead endpoint, wedged). Excluded on purpose, none of them being a stopped
#     worker: parked (a recorded decision for the captain - queued work, the
#     same line pane_blocked draws; count_decisions=1 includes them), paused (a
#     declared external wait), done, and any worker with no in-flight backlog
#     item (a leftover record, not work). An empty fleet is not idle: there is
#     nothing to stall. The away posture (state/.afk) neither enables nor
#     suppresses this; it measures work, not the captain's whereabouts. The
#     progress clock starts at the first tick that sees the fleet, so a restart
#     never fires on old history.
#
# CADENCE: an event fires when its condition holds AND at least
# <event>_interval_secs have passed since it last fired, so three stuck workers
# are one pulse per interval, naming how many. It stops the moment the
# condition clears: a condition only fires when due, and a due condition that
# does not hold fires nothing. fleet_idle alone is also read off-due to keep its
# progress clock current, and every fleet_idle scan runs at most once per
# IDLE_SCAN_FLOOR_SECS. The last-fired time is durable
# (state/.light-alert-last-<event>), so a watcher restart keeps the cadence.
#
# FAILURE POSTURE: this runs beside fleet supervision and must never harm it. It
# is started detached by the watcher, serialized by its own lock, and every
# failure is one log line. A condition that cannot be evaluated does not fire.
# Pulse failures stay inside fm-light-alert.sh's own posture.
#
# CONFIGURATION: config/light-alert-conditions, local and gitignored. An absent
# file disables everything, so a clone never alarms on a stranger's fleet.
# Lamps and the Home Assistant address live in config/light-alert, not here.
#   tick_interval_secs=30            floor 30: the watcher calls this each poll
#   pane_blocked_enabled=1
#   pane_blocked_event=pane-blocked
#   pane_blocked_interval_secs=1200
#   pane_blocked_dwell_secs=300
#   pane_blocked_require_dialog=1
#   fleet_idle_enabled=1
#   fleet_idle_event=fleet-idle
#   fleet_idle_interval_secs=1200
#   fleet_idle_window_secs=900
#   fleet_idle_count_decisions=0
# Every key has an FM_LIGHT_ALERT_TICK_<KEY> environment override. The event
# names are configuration, so renaming one touches no logic.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, FM_DATA_OVERRIDE
# as for every bin/ script. FM_LIGHT_ALERT_TICK_SOURCE_ONLY=1 loads the
# functions and returns, for tests. FM_LIGHT_ALERT_BIN replaces the pulse
# command and FM_LIGHT_ALERT_CREW_STATE the crew-state reader (tests only).
#
# Exit status: `tick` always 0 (a supervision helper never fails its caller),
# `status` 0, usage error 3.
set -u
# Deliberately NOT forcing LC_ALL=C for the whole script: under it tmux prints an
# underscore where a tab was requested, so the shared focus probe reads `unknown`
# for every tmux pane and the condition silently never fires. Only the awk calls
# that need byte semantics set it themselves.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG_FILE="$CONFIG/light-alert-conditions"
LOG="${FM_LIGHT_ALERT_LOG:-$STATE/light-alert.log}"
LOG_MAX_BYTES=${FM_LIGHT_ALERT_LOG_MAX_BYTES:-262144}
PULSE_BIN="${FM_LIGHT_ALERT_BIN:-$SCRIPT_DIR/fm-light-alert.sh}"
CREW_STATE_BIN="${FM_LIGHT_ALERT_CREW_STATE:-$SCRIPT_DIR/fm-crew-state.sh}"
TICK_LOCK="$STATE/.light-alert-tick.lock"
TICK_MARK="$STATE/.light-alert-tick"
PROGRESS_MARK="$STATE/.light-alert-progress"
IDLE_SCAN_MARK="$STATE/.light-alert-idle-scan"
IDLE_SCAN_FLOOR_SECS=300
TICK_FLOOR_SECS=30

# The registered conditions. Adding one is: add its name here, define
# cond_<name>, add its report phrase in condition_reason, and give it a stanza
# in CFG and the configuration block above.
CONDITIONS="pane_blocked fleet_idle"

CFG_KEYS="tick_interval_secs pane_blocked_enabled pane_blocked_event
  pane_blocked_interval_secs pane_blocked_dwell_secs pane_blocked_require_dialog
  fleet_idle_enabled fleet_idle_event fleet_idle_interval_secs
  fleet_idle_window_secs fleet_idle_count_decisions"

cfg_get() { local var="CFG_V_$1"; printf '%s' "${!var:-}"; }
cfg_set() { printf -v "CFG_V_$1" '%s' "$2"; }
cfg_known() { case " $(printf '%s' "$CFG_KEYS" | tr '\n' ' ' | tr -s ' ') " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

cfg_defaults() {
  cfg_set tick_interval_secs 30
  cfg_set pane_blocked_enabled 0
  cfg_set pane_blocked_event pane-blocked
  cfg_set pane_blocked_interval_secs 1200
  cfg_set pane_blocked_dwell_secs 300
  cfg_set pane_blocked_require_dialog 1
  cfg_set fleet_idle_enabled 0
  cfg_set fleet_idle_event fleet-idle
  cfg_set fleet_idle_interval_secs 1200
  cfg_set fleet_idle_window_secs 900
  cfg_set fleet_idle_count_decisions 0
}
cfg_defaults

# What a condition reports back: how many things matched and who they are.
COND_COUNT=0
COND_DETAIL=
# Per-task evidence gathered once per evaluation and shared by the conditions.
TASK_IDS=()
T_META=(); T_KIND=(); T_BACKEND=(); T_TARGET=(); T_LABEL=()
LIBS_LOADED=0
READ_ONLY=0

usage() {
  echo "usage: fm-light-alert-tick.sh tick | status" >&2
  exit 3
}

now_epoch() { date +%s; }

log() {  # <level> <message>
  local level=$1 msg=$2 line size=0
  [ "$READ_ONLY" != 1 ] || return 0
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $level fm-light-alert-tick: $msg"
  if [ -d "$STATE" ] && [ ! -L "$STATE" ]; then
    [ ! -f "$LOG" ] || size=$(wc -c < "$LOG" 2>/dev/null) || size=0
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
    [ "$size" -lt "$LOG_MAX_BYTES" ] || mv -f "$LOG" "$LOG.1" 2>/dev/null || true
    printf '%s\n' "$line" >> "$LOG" 2>/dev/null || printf '%s\n' "$line" >&2
  else
    printf '%s\n' "$line" >&2
  fi
}

# --- configuration ----------------------------------------------------------

load_config() {
  local line key value env_name env_value
  if [ -f "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      case "$line" in *=*) ;; *) continue ;; esac
      key=${line%%=*}
      value=${line#*=}
      key=${key//[[:space:]]/}
      value=${value#"${value%%[![:space:]]*}"}
      value=${value%"${value##*[![:space:]]}"}
      cfg_known "$key" && cfg_set "$key" "$value"
    done < "$CONFIG_FILE"
  fi
  for key in $CFG_KEYS; do
    env_name="FM_LIGHT_ALERT_TICK_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
    env_value=${!env_name:-}
    [ -z "$env_value" ] || cfg_set "$key" "$env_value"
  done
}

# A malformed number falls back to its default instead of becoming a loop that
# fires on every tick or never.
cfg_uint() {  # <key> <fallback>
  local v
  v=$(cfg_get "$1")
  case "$v" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$((10#$v))" ;; esac
}

cfg_on() {  # <key>
  case "$(cfg_get "$1")" in 1|on|true|yes) return 0 ;; *) return 1 ;; esac
}

# An event name becomes part of a filename, so it is held to a plain alphabet.
event_name_valid() {  # <name>
  case "$1" in ''|*[!A-Za-z0-9._-]*|.*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

# --- shared evidence --------------------------------------------------------

# The watcher's per-window marker key (bin/fm-watch.sh window_key): `:`, `/` and
# `.` become `_`. Read-only here; the watcher is the only writer of the markers.
window_key() {  # <window>
  local key=${1//:/_}
  key=${key//\//_}
  printf '%s' "${key//./_}"
}

file_mtime() {  # <path>
  if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# The libraries that own backend, composer, busy-state, meta and lock reading. A
# home that cannot load them has no conditions to evaluate.
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-tmux-lib.sh
  . "$SCRIPT_DIR/fm-tmux-lib.sh" 2>/dev/null || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" 2>/dev/null || return 1
  # shellcheck source=bin/fm-busy-lib.sh
  . "$SCRIPT_DIR/fm-busy-lib.sh" 2>/dev/null || return 1
  # shellcheck source=bin/fm-composer-lib.sh
  . "$SCRIPT_DIR/fm-composer-lib.sh" 2>/dev/null || return 1
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" 2>/dev/null || return 1
  LIBS_LOADED=1
}

# Every local task with a recorded endpoint. A remote secondmate's endpoint is
# on another host and is not read here.
collect_tasks() {
  local meta id kind
  TASK_IDS=()
  T_META=(); T_KIND=(); T_BACKEND=(); T_TARGET=(); T_LABEL=()
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    [ -n "$(fm_backend_target_of_meta "$meta")" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ -n "$kind" ] || kind=ship
    TASK_IDS+=("$id")
    T_META+=("$meta")
    T_KIND+=("$kind")
    T_BACKEND+=("$(fm_backend_of_meta "$meta")")
    T_TARGET+=("$(fm_backend_target_of_meta "$meta")")
    T_LABEL+=("fm-$id")
  done
}

# 0 when the task's agent is provably alive. A backend with no recovery-grade
# classifier answers `unverified`, read as alive only while the endpoint exists.
task_agent_alive() {  # <task index>
  local i=$1 verdict
  verdict=$(fm_backend_agent_state "${T_BACKEND[$i]}" "${T_TARGET[$i]}" 2>/dev/null || true)
  case "$verdict" in
    alive) return 0 ;;
    unverified) fm_backend_target_exists "${T_BACKEND[$i]}" "${T_TARGET[$i]}" "${T_LABEL[$i]}" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# Seconds the pane has been unchanged, from the watcher's own marker. Fails when
# the watcher has not tracked the window, which every caller reads as "no
# evidence of a frozen pane" and therefore does not fire on.
pane_frozen_secs() {  # <task index>
  local mtime now
  mtime=$(file_mtime "$STATE/.hash-$(window_key "${T_TARGET[$1]}")") || return 1
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  now=$(now_epoch)
  [ "$mtime" -le "$now" ] || return 1
  printf '%s' $(( now - mtime ))
}

# Dialog evidence from independent signals; any one carries a positive.
# 1. A dialog bin/fm-composer-lib.sh names from recorded structure.
# 2. A harness launch-prompt signature from bin/fm-busy-lib.sh (trust dialogs).
# 3. A selected numbered option beside a confirm/cancel footer, the shape the
#    verified Claude Code dialogs render (trust, approval, usage limit).
# Reads the captured tail on stdin and prints which signal matched.
dialog_evidence() {  # <harness>
  local harness=$1 buf name
  buf=$(cat)
  if name=$(fm_composer_blocking_dialog "$buf" 2>/dev/null); then
    printf 'named:%s' "$name"
    return 0
  fi
  if printf '%s' "$buf" | fm_busy_launch_prompt_parked "$harness" 2>/dev/null; then
    printf 'launch-prompt'
    return 0
  fi
  if printf '%s\n' "$buf" | LC_ALL=C awk '
      /^[[:space:]│┃]*(❯|›|▶|>)[[:space:]]+[0-9]+[.)][[:space:]]/ { sel = 1 }
      /(Enter to confirm|Esc to cancel|Do you want to|Press enter to)/ { foot = 1 }
      END { exit !(sel && foot) }'; then
    printf 'selection-dialog'
    return 0
  fi
  return 1
}

# --- conditions -------------------------------------------------------------

# Each returns 0 when it holds, having set COND_COUNT and COND_DETAIL.

cond_pane_blocked() {
  local i id dwell frozen safety capture harness evidence matched_ids=''
  local require=0
  dwell=$(cfg_uint pane_blocked_dwell_secs 300)
  cfg_on pane_blocked_require_dialog && require=1
  COND_COUNT=0
  COND_DETAIL=
  for ((i = 0; i < ${#TASK_IDS[@]}; i++)); do
    id=${TASK_IDS[$i]}
    frozen=$(pane_frozen_secs "$i") || continue
    [ "$frozen" -ge "$dwell" ] || continue
    task_agent_alive "$i" || continue
    safety=$(fm_backend_input_guard_state "${T_BACKEND[$i]}" "${T_TARGET[$i]}" "${T_LABEL[$i]}" 2>/dev/null) || continue
    case "$safety" in composer-*) ;; *) continue ;; esac
    evidence='pending composer'
    if [ "$require" != 1 ] && [ "$safety" != composer-pending ]; then
      continue
    fi
    if [ "$require" = 1 ]; then
      capture=$(fm_backend_capture "${T_BACKEND[$i]}" "${T_TARGET[$i]}" 40 "${T_LABEL[$i]}" 2>/dev/null) || continue
      harness=$(fm_meta_get "${T_META[$i]}" harness)
      evidence=$(printf '%s' "$capture" | dialog_evidence "$harness") || continue
    fi
    log info "pane_blocked: $id frozen ${frozen}s, $evidence"
    COND_COUNT=$((COND_COUNT + 1))
    matched_ids="${matched_ids:+$matched_ids, }$id"
  done
  COND_DETAIL=$matched_ids
  [ "$COND_COUNT" -gt 0 ]
}

# Ids of the backlog's In flight items. An absent backlog is no items.
in_flight_ids() {
  [ -f "$DATA/backlog.md" ] || return 0
  LC_ALL=C awk '
    /^## / { inflight = ($0 ~ /^## In flight[[:space:]]*$/); next }
    inflight && /^- \[[ xX]\] [A-Za-z0-9._-]+ - / { line = $0; sub(/^- \[[ xX]\] /, "", line); sub(/ - .*/, "", line); print line }
  ' "$DATA/backlog.md" 2>/dev/null
}

# Record that something progressed now. The mark holds one epoch. `status`
# reads only, so it never starts or moves the clock.
progress_seen() {  # <now>
  [ "${READ_ONLY:-0}" != 1 ] || return 0
  printf '%s\n' "$1" > "$PROGRESS_MARK" 2>/dev/null || true
}

cond_fleet_idle() {
  local i id window now since moved frozen line verdict src matched_ids='' stalled=0
  local count_decisions=0 inflight
  window=$(cfg_uint fleet_idle_window_secs 900)
  cfg_on fleet_idle_count_decisions && count_decisions=1
  now=$(now_epoch)
  COND_COUNT=0
  COND_DETAIL=
  inflight=" $(in_flight_ids | tr '\n' ' ') "
  for ((i = 0; i < ${#TASK_IDS[@]}; i++)); do
    id=${TASK_IDS[$i]}
    [ "${T_KIND[$i]}" != secondmate ] || continue
    [ -d "$(fm_meta_get "${T_META[$i]}" worktree)" ] || continue
    line=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$CREW_STATE_BIN" "$id" 2>/dev/null | head -n 1) || line=
    case "$line" in state:*) ;; *) continue ;; esac
    verdict=${line#state: }
    verdict=${verdict%% *}
    src=${line#*source: }
    src=${src%% *}
    moved=0
    frozen=0
    if since=$(pane_frozen_secs "$i"); then
      if [ "$since" -lt "$window" ]; then moved=1; else frozen=1; fi
    fi
    case "$verdict" in
      working)
        # A pipeline step is progress on its own evidence. A merely busy pane
        # counts only while it is also moving: a wedged harness reports busy,
        # and one whose pane has not changed for the window is stalled.
        if [ "$src" = run-step ] || [ "$moved" = 1 ]; then
          progress_seen "$now"
          return 1
        fi
        if [ "$src" = pane ] && [ "$frozen" = 1 ]; then
          case "$inflight" in *" $id "*) stalled=$((stalled + 1)); matched_ids="${matched_ids:+$matched_ids, }$id" ;; esac
        fi
        ;;
      blocked|failed|unknown)
        case "$inflight" in *" $id "*) stalled=$((stalled + 1)); matched_ids="${matched_ids:+$matched_ids, }$id" ;; esac
        ;;
      parked)
        if [ "$count_decisions" = 1 ]; then
          case "$inflight" in *" $id "*) stalled=$((stalled + 1)); matched_ids="${matched_ids:+$matched_ids, }$id" ;; esac
        fi
        ;;
    esac
  done
  if [ "$stalled" -eq 0 ] || [ ! -f "$PROGRESS_MARK" ]; then
    progress_seen "$now"
    return 1
  fi
  since=$(cat "$PROGRESS_MARK" 2>/dev/null || echo "$now")
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  [ $(( now - since )) -ge "$window" ] || return 1
  COND_COUNT=$stalled
  COND_DETAIL=$matched_ids
  [ "$stalled" -gt 0 ]
}

# --- cadence ----------------------------------------------------------------

last_fired_path() { printf '%s/.light-alert-last-%s' "$STATE" "$1"; }

last_fired() {  # <event> -> epoch, or 0
  local v
  v=$(cat "$(last_fired_path "$1")" 2>/dev/null) || v=0
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s' "$v"
}

condition_reason() {  # <name> <event>
  case "$1" in
    pane_blocked) printf '%s: %s worker(s) stuck behind a dialog only the captain can answer (%s)' "$2" "$COND_COUNT" "$COND_DETAIL" ;;
    fleet_idle) printf '%s: no useful work under way, %s stalled worker(s) (%s)' "$2" "$COND_COUNT" "$COND_DETAIL" ;;
    *) printf '%s: %s matched (%s)' "$2" "$COND_COUNT" "$COND_DETAIL" ;;
  esac
}

# Evaluate one condition only when its event is DUE, so a condition that fired a
# minute ago is not re-read until the interval has passed. The one exception is
# fleet_idle's progress clock, which is refreshed off-due so it does not go
# stale between fires. Every fleet_idle scan, due or not, runs at most once per
# IDLE_SCAN_FLOOR_SECS. Not due and not holding are both silent, which is what
# makes the signal stop on its own.
run_condition() {  # <name>
  local name=$1 event interval now last reason scanned
  if ! cfg_on "${name}_enabled"; then
    [ "$name" != fleet_idle ] || rm -f "$PROGRESS_MARK" "$IDLE_SCAN_MARK"
    return 0
  fi
  event=$(cfg_get "${name}_event")
  event_name_valid "$event" || { log warn "$name: event name '$event' is not valid; not evaluating"; return 0; }
  interval=$(cfg_uint "${name}_interval_secs" 1200)
  [ "$interval" -gt 0 ] || interval=1200
  now=$(now_epoch)
  last=$(last_fired "$event")
  if [ "$name" = fleet_idle ]; then
    scanned=$(file_mtime "$IDLE_SCAN_MARK") || scanned=0
    [ $(( now - scanned )) -ge "$IDLE_SCAN_FLOOR_SECS" ] || return 0
    : > "$IDLE_SCAN_MARK" 2>/dev/null || true
  fi
  if [ "$now" -lt $(( last + interval )) ]; then
    [ "$name" != fleet_idle ] || cond_fleet_idle || true
    return 0
  fi
  "cond_$name" || return 0
  reason=$(condition_reason "$name" "$event")
  # Stamp before pulsing: a pulse takes tens of seconds, and a failed one must
  # not become a pulse on every tick for as long as the condition holds.
  printf '%s\n' "$now" > "$(last_fired_path "$event")" 2>/dev/null || true
  log info "firing $event: $reason"
  "$PULSE_BIN" pulse "$reason" >/dev/null 2>&1 || log warn "$event: pulse reported a failure (see the fm-light-alert lines)"
  return 0
}

# --- commands ---------------------------------------------------------------

cmd_tick() {
  local interval now last name
  load_config
  [ -f "$CONFIG_FILE" ] || return 0
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  interval=$(cfg_uint tick_interval_secs "$TICK_FLOOR_SECS")
  [ "$interval" -ge "$TICK_FLOOR_SECS" ] || interval=$TICK_FLOOR_SECS
  now=$(now_epoch)
  last=$(file_mtime "$TICK_MARK") || last=0
  [ $(( now - last )) -ge "$interval" ] || return 0
  load_libs || { log warn "could not load the supervision libraries; not evaluating"; return 0; }
  fm_lock_try_acquire "$TICK_LOCK" 2>/dev/null || return 0
  trap 'fm_lock_release "$TICK_LOCK" 2>/dev/null || true' EXIT
  : > "$TICK_MARK" 2>/dev/null || true
  collect_tasks
  for name in $CONDITIONS; do
    run_condition "$name"
  done
  return 0
}

cmd_status() {
  local name event now last interval
  READ_ONLY=1
  load_config
  load_libs || { echo "libraries: could not load"; return 1; }
  printf 'config: %s\n' "$([ -f "$CONFIG_FILE" ] && echo "$CONFIG_FILE" || echo "absent ($CONFIG_FILE) - everything disabled")"
  collect_tasks
  now=$(now_epoch)
  for name in $CONDITIONS; do
    event=$(cfg_get "${name}_event")
    interval=$(cfg_uint "${name}_interval_secs" 1200)
    last=$(last_fired "$event")
    printf '%s: enabled=%s event=%s interval=%ss last_fired=%s\n' "$name" \
      "$(cfg_on "${name}_enabled" && echo yes || echo no)" "$event" "$interval" \
      "$([ "$last" -gt 0 ] && echo "$(( now - last ))s ago" || echo never)"
    if cfg_on "${name}_enabled"; then
      if "cond_$name"; then
        printf '  holds now: yes, %s (%s)\n' "$COND_COUNT" "$COND_DETAIL"
      else
        printf '  holds now: no\n'
      fi
    fi
  done
}

[ -z "${FM_LIGHT_ALERT_TICK_SOURCE_ONLY:-}" ] || return 0 2>/dev/null || exit 0

case "${1:-}" in
  tick) [ "$#" -eq 1 ] || usage; (cmd_tick) || true; exit 0 ;;
  status) [ "$#" -eq 1 ] || usage; cmd_status; exit $? ;;
  *) usage ;;
esac
