#!/usr/bin/env bash
# fm-offload.sh - decide whether a new task runs on this PC, goes to the lent
# second PC, or waits.
#
# Usage:
#   fm-offload.sh record <task-id> eligible --project <name> --ram-gib <n>
#                 [--vram-gib <n>] [--load light|heavy|build] [--batch] --reason <text>
#   fm-offload.sh record <task-id> never [--load light|heavy|build] --reason <text>
#   fm-offload.sh decide <task-id>    print one line: "main|offload|hold: <reason>"
#   fm-offload.sh route <task-id>     decide, and on "offload" hand the queued
#                                     backlog item to the target second mate
#   fm-offload.sh status              print settings, readings, and the mode
#   fm-offload.sh meta <task-id>      task-record lines for bin/fm-spawn.sh
#   fm-offload.sh tick | probe | sampler   background sampling (see SAMPLING)
#
# The target is a remote second mate (docs/remote-secondmates.md), never a raw
# remote spawn: that home already clones, ships, and reports under its own
# supervision, and bin/fm-backlog-handoff.sh already moves an item there safely.
#
# ELIGIBILITY is recorded per task at intake and is never guessed. A task with
# no record is "never". Record "never" for:
#   - Nix builds and NixOS VM tests
#   - Windows apps, USB, audio, or microphone work
#   - local-only projects, and anything needing this PC's files, logins, hardware
#   - more than max_ram_gib of memory or max_vram_gib of graphics memory
#   - interactive or time-sensitive work
#   - anything outside the target's scope in data/secondmates.md
# "eligible" is GitHub-backed plain-Linux work that can resume from Git. The
# record step itself refuses a local-only project, a clone whose origin is not
# GitHub, and a size over the limits. --load says what the worker costs its PC:
# "heavy" for large suites or long compute, "build" for a heavy build or a NixOS
# VM test. --batch marks a long, non-interactive, heavy job. The record is
# data/<task-id>/offload; bin/fm-spawn.sh copies it into the task record, which
# is how running heavy workers are counted.
#
# DECISION, first match wins:
#   1. this PC is in critical pressure: offload when eligible and the target is
#      available, else hold
#   2. not eligible, or the target is unavailable: main
#   3. offload mode is on (see MODE): offload
#   4. a batch job while this PC runs a "build" worker, or while the target is
#      idle and this PC runs proactive_heavy heavy workers: offload
#   5. this PC runs proactive_heavy heavy workers and the target none: offload
#   6. main
# The target is available when its last reading is at most stale_secs old, says
# it is lent, and shows enough memory, low enough load, and a free worker place.
# A task routed there in the last routed_grace_secs holds a place until its
# worker appears. Heavy workers are counted from the task records of every local
# Firstmate home, leaving out second mates and tasks whose PR is ready.
#
# MODE: memory and load are medians over window_secs; pressure is the kernel's
# own 60 s average; swap-in is the rate over swap_window_secs. Offload mode
# starts when any *_enter limit is crossed and ends once every reading has been
# past its *_exit limit for calm_secs without a break. Each heavy worker started
# in the last window_secs reserves reserve_gib against those enter/exit memory
# limits only. Critical pressure is raw MemAvailable below critical_mem_gib or
# memory pressure above critical_psi_mem, without the reserve. A reading this
# kernel does not provide is ignored.
#
# SAMPLING: bin/fm-watch.sh keeps one detached "sampler" running while
# config/offload exists. It reads this PC every 5 s and the target every 10 s
# (every 60 s once it has been unavailable for preempt_secs, every 600 s while
# its Firstmate copy is too old to answer), and exits by itself when supervision
# has stopped for 10 minutes. "decide" takes one reading of this PC and otherwise
# only reads files, so it never waits on the network.
#
# PREEMPTION: when the target has been taken back or unreachable for
# preempt_secs while its home had running workers, one "check: offload-preempted"
# wake names them, and one "check: offload-resumed" wake follows when it returns.
# Dispatching urgent work again is Firstmate's decision, not automated: only
# commits already pushed can be picked up here, and only Firstmate can judge what
# is urgent and later stop the duplicate.
#
# CONFIGURATION: config/offload, local and gitignored, key=value lines. An absent
# file turns the whole feature off. target=<second mate id> is required; every
# other key overrides a default in DEFAULTS below. An unknown key or a value that
# is not a number is an error, and bin/fm-spawn.sh then warns and spawns here.
#
# Exit status: 0; route exits 3 for "main" and 75 for "hold" or a target that
# closed meanwhile; 2 usage or configuration error.
# shellcheck disable=SC2154 # load_config assigns every CFG_ name from DEFAULTS.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
CONFIG_FILE="$CONFIG/offload"
DIR="$STATE/offload"
SAMPLES="$DIR/samples"
MODE_FILE="$DIR/mode"
REMOTE_FILE="$DIR/remote"
PROC=${FM_OFFLOAD_PROC_ROOT:-/proc}

DEFAULTS='
mem_enter_gib=12            mem_exit_gib=16
load_enter_per_core=0.80    load_exit_per_core=0.60
psi_mem_enter=10            psi_mem_exit=3
psi_cpu_enter=25            psi_cpu_exit=10
swapin_enter_mib=10         swapin_exit_mib=1
critical_mem_gib=6          critical_psi_mem=25
window_secs=30              calm_secs=60
swap_window_secs=15         reserve_gib=2
remote_min_mem_gib=5        remote_max_load=9.0
remote_max_workers=3        stale_secs=30
remote_idle_load=2          remote_idle_mem_gib=10
proactive_heavy=2           routed_grace_secs=900
preempt_secs=180            max_ram_gib=12
max_vram_gib=10
'

die() { printf 'error: %s\n' "$1" >&2; exit "${2:-2}"; }
usage() { sed -n '5,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "${#1}" -le 15 ]; }
is_number() { printf '%s\n' "$1" | grep -Eq '^[0-9]{1,9}(\.[0-9]{1,6})?$'; }
now() { printf '%s\n' "${FM_OFFLOAD_NOW:-$(date +%s)}"; }
# Bash has no decimal comparison.
less() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }

cfg() { local var="CFG_$1"; printf '%s' "${!var}"; }
field() { # <file> <key>
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | tail -1
}
publish() { # <path>; content on stdin
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  if cat > "$tmp" && mv -f -- "$tmp" "$1"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

load_config() {
  local pair line key value
  CFG_target=
  for pair in $DEFAULTS; do printf -v "CFG_${pair%%=*}" '%s' "${pair#*=}"; done
  [ -f "$CONFIG_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//[[:space:]]/}
    case "$line" in ''|'#'*) continue ;; *=*) ;; *) die "$CONFIG_FILE: not key=value: $line" ;; esac
    key=${line%%=*}
    value=${line#*=}
    if [ "$key" = target ]; then
      case "$value" in ''|-*|*[!A-Za-z0-9._-]*) die "$CONFIG_FILE: target is not a second mate id" ;; esac
    else
      case "$DEFAULTS" in *[[:space:]]"$key="*) ;; *) die "$CONFIG_FILE: unknown key $key" ;; esac
      is_number "$value" || die "$CONFIG_FILE: $key is not a number"
      case "$key" in *_secs) is_uint "$value" || die "$CONFIG_FILE: $key is not a whole number" ;; esac
    fi
    printf -v "CFG_$key" '%s' "$value"
  done < "$CONFIG_FILE"
  [ -n "$CFG_target" ] || die "$CONFIG_FILE: target is missing"
}

check_id() {
  case "${1:-}" in ''|.*|-*|*[!A-Za-z0-9._-]*) die "invalid task id" ;; esac
}

# --- this PC ------------------------------------------------------------------

# One reading: <epoch> <MemAvailable KiB> <load1> <memory PSI> <cpu PSI> <pswpin>
read_sample() {
  local mem='' load='' psi_mem='' psi_cpu='' swap=''
  [ ! -r "$PROC/meminfo" ] || mem=$(awk '$1 == "MemAvailable:" { print $2; exit }' "$PROC/meminfo")
  [ ! -r "$PROC/loadavg" ] || load=$(awk '{ print $1; exit }' "$PROC/loadavg")
  psi_mem=$(read_psi memory)
  psi_cpu=$(read_psi cpu)
  [ ! -r "$PROC/vmstat" ] || swap=$(awk '$1 == "pswpin" { print $2; exit }' "$PROC/vmstat")
  printf '%s %s %s %s %s %s\n' "$(now)" "${mem:--}" "${load:--}" "${psi_mem:--}" "${psi_cpu:--}" "${swap:--}"
}
read_psi() { # <resource>; a kernel can have the file and still refuse the read
  [ -r "$PROC/pressure/$1" ] || return 0
  awk '$1 == "some" { sub(/.*avg60=/, ""); print $1; exit }' "$PROC/pressure/$1" 2>/dev/null || true
}

# Set HEAVY, BUILD, and FRESH (heavy workers started inside the window) from the
# task records of every local home, or of this one when the others are unreadable.
count_heavy() {
  local dir now_epoch counts
  local -a metas=() dirs=("$STATE")
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  if fm_local_firstmate_state_dirs "$STATE" 2>/dev/null; then dirs=("${FM_LOCAL_FIRSTMATE_STATES[@]}"); fi
  for dir in "${dirs[@]}"; do
    for meta in "$dir"/*.meta; do
      [ -f "$meta" ] && [ -r "$meta" ] && metas+=("$meta")
    done
  done
  HEAVY=0 BUILD=0 FRESH=0
  [ "${#metas[@]}" -gt 0 ] || return 0
  now_epoch=$(now)
  counts=$(awk -v now="$now_epoch" -v window="$CFG_window_secs" '
    function flush() {
      if (kind != "secondmate" && pr == "" && (load == "heavy" || load == "build")) {
        heavy++
        if (load == "build") build++
        if (started > 0 && now - started <= window) fresh++
      }
      kind = pr = load = ""; started = 0
    }
    FNR == 1 { flush() }
    /^kind=/ { kind = substr($0, 6) }
    /^pr=/ { pr = substr($0, 4) }
    /^offload_load=/ { load = substr($0, 14) }
    /^spawn_gen=s/ { started = substr($0, 12) + 0 }
    END { flush(); print heavy + 0, build + 0, fresh + 0 }
  ' "${metas[@]}")
  read -r HEAVY BUILD FRESH <<< "$counts"
}

# Turn sample lines on stdin into readings and verdicts. Sets M_MEM M_LOAD
# M_PSI_MEM M_PSI_CPU M_SWAP ("-" when unknown), M_CALM, M_TRIP, M_CRITICAL.
evaluate() {
  local cores out
  cores=${FM_OFFLOAD_CORES:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
  out=$(awk -v now="$(now)" -v cores="$cores" -v page="$(getconf PAGESIZE 2>/dev/null || echo 4096)" \
    -v reserve="$FRESH" -v each="$CFG_reserve_gib" -v window="$CFG_window_secs" -v swapwin="$CFG_swap_window_secs" \
    -v mem_in="$CFG_mem_enter_gib" -v mem_out="$CFG_mem_exit_gib" \
    -v load_in="$CFG_load_enter_per_core" -v load_out="$CFG_load_exit_per_core" \
    -v pm_in="$CFG_psi_mem_enter" -v pm_out="$CFG_psi_mem_exit" \
    -v pc_in="$CFG_psi_cpu_enter" -v pc_out="$CFG_psi_cpu_exit" \
    -v sw_in="$CFG_swapin_enter_mib" -v sw_out="$CFG_swapin_exit_mib" \
    -v crit_mem="$CFG_critical_mem_gib" -v crit_pm="$CFG_critical_psi_mem" '
    function median(a, n,   i, j, t) {
      for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j > 0 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t }
      return n % 2 ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2
    }
    function trip(text) { why = why (why == "" ? "" : ", ") text }
    function show(v, f) { return v == "-" ? "-" : sprintf(f, v) }
    NF != 6 || $1 > now || now - $1 > window { next }
    {
      if ($2 != "-") mems[++nm] = $2 / 1048576
      if ($3 != "-") loads[++nl] = $3 + 0
      pm = $4; pc = $5
      if ($6 != "-") { at[++ns] = $1; pages[ns] = $6 }
    }
    END {
      mem = load = swap = "-"
      if (pm == "") pm = "-"
      if (pc == "") pc = "-"
      calm = 1; why = critical = ""
      if (nm) {
        raw = median(mems, nm)
        mem = raw - reserve * each
        if (mem < mem_in + 0) trip(sprintf("memory available %.1f GiB", mem))
        if (mem <= mem_out + 0) calm = 0
        if (raw < crit_mem + 0) critical = sprintf("only %.1f GiB memory available", raw)
      }
      if (nl) {
        load = median(loads, nl)
        if (load > load_in * cores) trip(sprintf("load %.1f on %d cores", load, cores))
        if (load >= load_out * cores) calm = 0
      }
      if (pm != "-") {
        if (pm > pm_in + 0) trip(sprintf("memory pressure %.0f%%", pm))
        if (pm >= pm_out + 0) calm = 0
        if (pm > crit_pm + 0) critical = critical (critical == "" ? "" : ", ") sprintf("memory pressure %.0f%%", pm)
      }
      if (pc != "-") {
        if (pc > pc_in + 0) trip(sprintf("cpu pressure %.0f%%", pc))
        if (pc >= pc_out + 0) calm = 0
      }
      for (i = ns - 1; i > 0; i--) if (at[ns] - at[i] >= swapwin) {
        if (pages[ns] >= pages[i]) swap = (pages[ns] - pages[i]) * page / 1048576 / (at[ns] - at[i])
        break
      }
      if (swap != "-") {
        if (swap > sw_in + 0) trip(sprintf("swap-in %.0f MiB/s", swap))
        if (swap >= sw_out + 0) calm = 0
      }
      printf "%s|%s|%s|%s|%s|%d|%s|%s\n", show(mem, "%.1f"), show(load, "%.2f"), pm, pc, show(swap, "%.1f"), calm, why, critical
    }')
  IFS='|' read -r M_MEM M_LOAD M_PSI_MEM M_PSI_CPU M_SWAP M_CALM M_TRIP M_CRITICAL <<< "$out"
}

# Current readings plus the mode the sampler holds. A mode the sampler stopped
# refreshing is not trusted; the one fresh reading then decides alone.
measure() {
  local at
  count_heavy
  evaluate < <({ [ ! -f "$SAMPLES" ] || cat "$SAMPLES"; read_sample; })
  MODE=normal MODE_FRESH=0
  at=$(field "$MODE_FILE" at)
  if is_uint "$at" && [ $(($(now) - at)) -le "$CFG_stale_secs" ]; then
    MODE_FRESH=1
    [ "$(field "$MODE_FILE" mode)" != offload ] || MODE=offload
  fi
  [ -z "$M_TRIP" ] || MODE=offload
}

tick() {
  local now_epoch line at mode calm_since
  mkdir -p "$DIR"
  now_epoch=$(now)
  line=$(read_sample)
  { [ ! -f "$SAMPLES" ] || awk -v min=$((now_epoch - CFG_window_secs)) '$1 >= min' "$SAMPLES"; printf '%s\n' "$line"; } |
    publish "$SAMPLES"
  count_heavy
  evaluate < "$SAMPLES"
  at=$(field "$MODE_FILE" at)
  mode=$(field "$MODE_FILE" mode)
  calm_since=$(field "$MODE_FILE" calm_since)
  is_uint "$at" || at=0
  is_uint "$calm_since" || calm_since=0
  # A gap in sampling proves nothing about the time in between.
  [ $((now_epoch - at)) -le "$CFG_stale_secs" ] || calm_since=0
  if [ -n "$M_TRIP" ]; then
    mode=offload calm_since=0
  elif [ "$mode" = offload ]; then
    if [ "$M_CALM" -eq 0 ]; then
      calm_since=0
    elif [ "$calm_since" -eq 0 ]; then
      calm_since=$now_epoch
    elif [ $((now_epoch - calm_since)) -ge "$CFG_calm_secs" ]; then
      mode=normal calm_since=0
    fi
  else
    mode=normal calm_since=0
  fi
  printf 'at=%s\nmode=%s\ncalm_since=%s\n' "$now_epoch" "$mode" "$calm_since" | publish "$MODE_FILE"
}

# --- the target ---------------------------------------------------------------

word() { # <line> <key>
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1
}

wake() { # <key> <text>
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_wake_append check "$1" "check: $1: $2"
}

probe() {
  local started out='' rc=0 state_line load_line result=ok effective='' reason='' mem='' load='' ids
  local down_since preempted
  mkdir -p "$DIR"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  started=$(now)
  out=$(fm_run_timed 20 "$SCRIPT_DIR/fm-on.sh" "$CFG_target" fm-host-availability.sh load < /dev/null 2>/dev/null) || rc=$?
  ids=$(field "$REMOTE_FILE" ids)
  down_since=$(field "$REMOTE_FILE" down_since)
  preempted=$(field "$REMOTE_FILE" preempted)
  is_uint "$down_since" || down_since=0
  state_line=$(printf '%s\n' "$out" | sed -n 1p)
  load_line=$(printf '%s\n' "$out" | sed -n '/^load /p' | head -1)
  if [ "$rc" -eq 0 ] && [ -n "$load_line" ]; then
    effective=$(word "$state_line" effective)
    reason=$(word "$state_line" reason)
    mem=$(word "$load_line" mem_available_kib)
    load=$(word "$load_line" load1)
    ids=$(word "$load_line" ids)
    case "$ids" in *[!A-Za-z0-9._,-]*) ids='' ;; esac
    is_uint "$mem" || mem=
    is_number "$load" || load=
  elif [ "$rc" -eq 64 ]; then
    result=unsupported
  elif [ "$rc" -eq 69 ]; then
    # An older copy refuses the verb itself while the host is closed.
    effective=closed reason=unknown
  else
    result=unreachable
  fi
  if [ "$effective" = open ]; then
    down_since=0
    if [ -n "$preempted" ]; then
      ! wake offload-resumed "$CFG_target is lent again; its frozen work continues by itself: $preempted. Stop the copy there of anything you started again here" || preempted=
    fi
  elif [ "$result" != unsupported ]; then
    [ "$down_since" -gt 0 ] || down_since=$started
    if [ -z "$preempted" ] && [ -n "$ids" ] && [ $((started - down_since)) -ge "$CFG_preempt_secs" ]; then
      ! wake offload-preempted "$CFG_target has been ${effective:-$result}${reason:+ ($reason)} for $((started - down_since))s with work still on it: $ids. Start urgent work again here from its last pushed commit; the rest waits" || preempted=$ids
    fi
  fi
  printf '%s\n' "at=$started" "result=$result" "effective=$effective" "reason=$reason" \
    "mem_available_kib=$mem" "load1=$load" "ids=$ids" "down_since=$down_since" "preempted=$preempted" |
    publish "$REMOTE_FILE"
}

# Set R_OK and R_WHY (why not), R_WORKERS, and R_IDLE from the last reading.
read_remote() {
  local at now_epoch effective reason mem load ids marker id mem_gib
  R_OK=0 R_IDLE=0 R_WORKERS=0 R_WHY=
  now_epoch=$(now)
  ids=$(field "$REMOTE_FILE" ids)
  [ -z "$ids" ] || R_WORKERS=$(printf '%s\n' "$ids" | tr ',' '\n' | grep -c .)
  for marker in "$DIR"/routed/*; do
    [ -f "$marker" ] || continue
    id=${marker##*/}
    at=$(cat "$marker")
    is_uint "$at" && [ $((now_epoch - at)) -le "$CFG_routed_grace_secs" ] || continue
    case ",$ids," in *",$id,"*) ;; *) R_WORKERS=$((R_WORKERS + 1)) ;; esac
  done
  at=$(field "$REMOTE_FILE" at)
  if ! is_uint "$at"; then R_WHY="$CFG_target has not been read yet"; return 0; fi
  if [ "$(field "$REMOTE_FILE" result)" = unsupported ]; then
    R_WHY="the Firstmate copy on $CFG_target is too old to report its load"
    return 0
  fi
  if [ $((now_epoch - at)) -gt "$CFG_stale_secs" ]; then R_WHY="the last reading of $CFG_target is $((now_epoch - at))s old"; return 0; fi
  effective=$(field "$REMOTE_FILE" effective)
  reason=$(field "$REMOTE_FILE" reason)
  if [ "$(field "$REMOTE_FILE" result)" != ok ]; then R_WHY="$CFG_target is unreachable"; return 0; fi
  if [ "$effective" != open ]; then R_WHY="$CFG_target is not lent (${reason:-unknown})"; return 0; fi
  mem=$(field "$REMOTE_FILE" mem_available_kib)
  load=$(field "$REMOTE_FILE" load1)
  if [ -z "$mem" ] || [ -z "$load" ]; then R_WHY="$CFG_target did not report its load"; return 0; fi
  mem_gib=$(awk -v m="$mem" 'BEGIN { printf "%.2f", m / 1048576 }')
  if less "$mem_gib" "$CFG_remote_min_mem_gib"; then R_WHY="$CFG_target has only $mem_gib GiB memory available"; return 0; fi
  if ! less "$load" "$CFG_remote_max_load"; then R_WHY="$CFG_target has load $load"; return 0; fi
  if ! less "$R_WORKERS" "$CFG_remote_max_workers"; then R_WHY="$CFG_target already has $R_WORKERS workers"; return 0; fi
  R_OK=1
  if less "$load" "$CFG_remote_idle_load" && less "$CFG_remote_idle_mem_gib" "$mem_gib"; then R_IDLE=1; fi
}

# --- the task -----------------------------------------------------------------

record() {
  local id=${1:-} verdict=${2:-} project='' ram='' vram=0 load=light batch=0 reason='' origin posture
  check_id "$id"
  case "$verdict" in eligible|never) ;; *) usage ;; esac
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --batch) batch=1; shift; continue ;;
      --project|--ram-gib|--vram-gib|--load|--reason) [ "$#" -ge 2 ] || die "$1 needs a value" ;;
      *) usage ;;
    esac
    case "$1" in
      --project) project=$2 ;;
      --ram-gib) ram=$2 ;;
      --vram-gib) vram=$2 ;;
      --load) load=$2 ;;
      --reason) reason=$2 ;;
    esac
    shift 2
  done
  case "$load" in light|heavy|build) ;; *) die "--load must be light, heavy, or build" ;; esac
  [ "$batch" -eq 0 ] || [ "$load" != light ] || load=heavy
  reason=$(printf '%s' "$reason" | tr '\n\r\t' '   ')
  [ -n "${reason// /}" ] || die "--reason is required"
  if [ "$verdict" = eligible ]; then
    case "$project" in ''|.*|*/*) die "eligible needs --project <name>" ;; esac
    is_number "$ram" || die "eligible needs --ram-gib <number>"
    is_number "$vram" || die "--vram-gib must be a number"
    ! less "$CFG_max_ram_gib" "$ram" || die "$ram GiB of memory is over the $CFG_max_ram_gib GiB limit; record it as never"
    ! less "$CFG_max_vram_gib" "$vram" || die "$vram GiB of graphics memory is over the $CFG_max_vram_gib GiB limit; record it as never"
    posture=$("$SCRIPT_DIR/fm-project-mode.sh" "$project") || die "the registered posture of $project cannot be read"
    [ "${posture%% *}" != local-only ] || die "$project is local-only; record it as never"
    origin=$(git -C "$PROJECTS/$project" remote get-url origin 2>/dev/null) || origin=
    case "$origin" in
      git@github.com:*|https://github.com/*|ssh://git@github.com/*) ;;
      *) die "$project has no GitHub origin in $PROJECTS/$project; record it as never" ;;
    esac
  fi
  mkdir -p "$DATA/$id"
  printf '%s\n' "eligibility=$verdict" "load=$load" "batch=$batch" "project=$project" \
    "ram_gib=$ram" "vram_gib=$vram" "reason=$reason" | publish "$DATA/$id/offload"
  printf 'recorded %s: %s (%s)\n' "$id" "$verdict" "$reason"
}

# Set DECISION and WHY for one task.
decide() {
  local id=$1 file="$DATA/$1/offload" eligible=0 batch why_never
  if [ ! -f "$CONFIG_FILE" ]; then DECISION=main WHY="offloading is not configured"; return 0; fi
  [ "$(field "$file" eligibility)" != eligible ] || eligible=1
  batch=$(field "$file" batch)
  why_never=$(field "$file" reason)
  measure
  read_remote
  if [ -n "$M_CRITICAL" ]; then
    if [ "$eligible" -eq 1 ] && [ "$R_OK" -eq 1 ]; then
      DECISION=offload WHY="to $CFG_target, this PC is critically loaded ($M_CRITICAL)"
    else
      DECISION=hold WHY="this PC is critically loaded ($M_CRITICAL)"
      if [ "$eligible" -eq 1 ]; then WHY="$WHY and $R_WHY"; else WHY="$WHY and the task must run here"; fi
    fi
  elif [ "$eligible" -eq 0 ]; then
    DECISION=main WHY="the task must run here (${why_never:-eligibility was not recorded})"
  elif [ "$R_OK" -eq 0 ]; then
    DECISION=main WHY=$R_WHY
  elif [ "$MODE" = offload ]; then
    DECISION=offload WHY="to $CFG_target, this PC is loaded (${M_TRIP:-not yet calm for ${CFG_calm_secs}s})"
  elif [ "$batch" = 1 ] && [ "$BUILD" -ge 1 ]; then
    DECISION=offload WHY="to $CFG_target, a batch job while this PC runs a heavy build"
  elif [ "$batch" = 1 ] && [ "$R_IDLE" -eq 1 ] && ! less "$HEAVY" "$CFG_proactive_heavy"; then
    DECISION=offload WHY="to $CFG_target, a batch job while it is idle and this PC runs $HEAVY heavy workers"
  elif [ "$R_WORKERS" -eq 0 ] && ! less "$HEAVY" "$CFG_proactive_heavy"; then
    DECISION=offload WHY="to $CFG_target, it has no workers and this PC runs $HEAVY heavy ones"
  else
    DECISION=main WHY="this PC has room"
  fi
}

route() {
  local id=$1 rc=0
  decide "$id"
  printf '%s: %s\n' "$DECISION" "$WHY"
  case "$DECISION" in main) return 3 ;; hold) return 75 ;; esac
  mkdir -p "$DIR/routed"
  find "$DIR/routed" -type f -mmin +1440 -delete 2>/dev/null || true
  now > "$DIR/routed/$id"
  "$SCRIPT_DIR/fm-backlog-handoff.sh" "$CFG_target" "$id" || rc=$?
  [ "$rc" -eq 0 ] || rm -f -- "$DIR/routed/$id"
  return "$rc"
}

status() {
  local pair key
  if [ ! -f "$CONFIG_FILE" ]; then printf 'off: no %s\n' "$CONFIG_FILE"; return 0; fi
  measure
  read_remote
  printf 'mode: %s%s\n' "$MODE" "$([ "$MODE_FRESH" = 1 ] || printf ' (sampler not running, one reading)')"
  printf 'this PC: memory %s GiB, load %s, memory pressure %s%%, cpu pressure %s%%, swap-in %s MiB/s, heavy workers %s (%s builds)\n' \
    "$M_MEM" "$M_LOAD" "$M_PSI_MEM" "$M_PSI_CPU" "$M_SWAP" "$HEAVY" "$BUILD"
  [ -z "$M_TRIP" ] || printf 'over the limit: %s\n' "$M_TRIP"
  [ -z "$M_CRITICAL" ] || printf 'critical: %s\n' "$M_CRITICAL"
  if [ "$R_OK" = 1 ]; then
    printf '%s: available, load %s, %s workers\n' "$CFG_target" "$(field "$REMOTE_FILE" load1)" "$R_WORKERS"
  else
    printf '%s: unavailable, %s\n' "$CFG_target" "$R_WHY"
  fi
  for pair in $DEFAULTS; do key=${pair%%=*}; printf '%s=%s\n' "$key" "$(cfg "$key")"; done
}

# --- background loop ----------------------------------------------------------

sampler() {
  local lock="$DIR/sampler.lock" next_probe=0 probe_pid='' beat now_epoch down interval
  [ -f "$CONFIG_FILE" ] && [ -d "$STATE" ] || return 0
  mkdir -p "$DIR"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_try_acquire "$lock" || return 0
  # shellcheck disable=SC2064 # The lock path is fixed now.
  trap "fm_lock_release '$lock'" EXIT
  trap 'exit 143' TERM INT HUP
  while [ -f "$CONFIG_FILE" ] && [ -d "$DIR" ] && [ -d "$SCRIPT_DIR" ]; do
    now_epoch=$(date +%s)
    beat=$(fm_path_mtime "$STATE/.last-watcher-beat" 2>/dev/null) || beat=0
    [ $((now_epoch - beat)) -le 600 ] || break
    # Each step runs in its own shell, so a failed reading or a config edited
    # into an error skips one turn instead of ending the loop.
    "$SCRIPT_DIR/fm-offload.sh" tick || true
    if [ "$now_epoch" -ge "$next_probe" ] && { [ -z "$probe_pid" ] || ! kill -0 "$probe_pid" 2>/dev/null; }; then
      "$SCRIPT_DIR/fm-offload.sh" probe &
      probe_pid=$!
      interval=10
      down=$(field "$REMOTE_FILE" down_since)
      if is_uint "$down" && [ "$down" -gt 0 ] && [ $((now_epoch - down)) -gt "$CFG_preempt_secs" ]; then interval=60; fi
      [ "$(field "$REMOTE_FILE" result)" != unsupported ] || interval=600
      next_probe=$((now_epoch + interval))
    fi
    sleep 5
  done
}

[ "$#" -ge 1 ] || usage
VERB=$1
shift
case "$VERB" in
  record) load_config; record "$@" ;;
  decide)
    [ "$#" -eq 1 ] || usage
    check_id "$1"
    load_config
    decide "$1"
    printf '%s: %s\n' "$DECISION" "$WHY"
    ;;
  route) [ "$#" -eq 1 ] || usage; check_id "$1"; load_config; route "$1" ;;
  meta)
    [ "$#" -eq 1 ] || usage
    check_id "$1"
    [ -f "$DATA/$1/offload" ] || exit 0
    printf 'offload=%s\noffload_load=%s\n' "$(field "$DATA/$1/offload" eligibility)" "$(field "$DATA/$1/offload" load)"
    ;;
  status) load_config; status ;;
  tick|probe) load_config; [ -f "$CONFIG_FILE" ] || exit 0; "$VERB" ;;
  sampler) load_config; sampler ;;
  *) usage ;;
esac
