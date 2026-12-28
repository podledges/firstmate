#!/usr/bin/env bash
# The offload rule (bin/fm-offload.sh owns it), driven through its commands with
# a fixture /proc, a fixed clock, and a fake ssh that answers as the lent PC.
# tests/fm-project-capacity.test.sh covers what bin/fm-spawn.sh does with the
# answer, and tests/fm-host-availability.test.sh the remote side of the reading.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-offload)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
OFFLOAD="$ROOT/bin/fm-offload.sh"
T0=1800000000
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
cat "$FM_FAKE_REMOTE" 2>/dev/null
exit "$(cat "$FM_FAKE_REMOTE.rc" 2>/dev/null || echo 0)"
SH
chmod +x "$FAKEBIN/fake-ssh"

N=0
new_home() { # [config line...]; a calm PC and an idle, lent target
  N=$((N + 1))
  H="$TMP_ROOT/home$N"
  mkdir -p "$H/state" "$H/config" "$H/data" "$H/projects" "$H/proc/pressure"
  printf '%s\n' 'target=lab' "$@" > "$H/config/offload"
  printf '%s\n' "- lab - Overflow (host: lab-host; root: /r/code; home: /r/home; scope: overflow; projects: ; added 2026-01-01)" \
    > "$H/data/secondmates.md"
  printf '%s\n' "- app - App (added 2026-01-01)" "- secret [local-only] - Local (added 2026-01-01)" > "$H/data/projects.md"
  git init -q "$H/projects/app"
  git -C "$H/projects/app" remote add origin https://github.com/o/app.git
  NOW=$T0
  pc 30 2 0 0 0
  remote open ok 12 5
}
pc() { # <mem GiB> <load1> <memory PSI> <cpu PSI> <pswpin pages>
  printf 'MemTotal: 49000000 kB\nMemAvailable: %s kB\n' "$(awk -v g="$1" 'BEGIN { printf "%d", g * 1048576 }')" > "$H/proc/meminfo"
  printf '%s 1.00 1.00 1/100 1\n' "$2" > "$H/proc/loadavg"
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=99.00 avg300=0.00 total=1\n' "$3" > "$H/proc/pressure/memory"
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\n' "$4" > "$H/proc/pressure/cpu"
  printf 'pswpin %s\n' "$5" > "$H/proc/vmstat"
}
remote() { # <effective> <reason> <mem GiB> <load1> [ids]
  printf 'v=1 mode=lend effective=%s reason=%s updated=1\nload mem_available_kib=%s load1=%s ids=%s\n' \
    "$1" "$2" "$(($3 * 1048576))" "$4" "${5:-}" > "$H/remote"
  rm -f "$H/remote.rc"
}
off() {
  FM_HOME="$H" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_PROJECTS_OVERRIDE='' \
    FM_OFFLOAD_PROC_ROOT="$H/proc" FM_OFFLOAD_CORES=16 FM_OFFLOAD_NOW="$NOW" \
    FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_FAKE_REMOTE="$H/remote" "$OFFLOAD" "$@" 2>&1
}
eligible() { off record t1 eligible --project app --ram-gib 4 --reason 'plain test suite' "$@" >/dev/null || fail "record refused"; }
worker() { # <id> <load> [extra meta line...]
  local id=$1 load=$2
  shift 2
  fm_write_meta "$H/state/$id.meta" "kind=ship" "offload_load=$load" "spawn_gen=s$((T0 - 5000)).1.1" "$@"
}
expect() { # <label> <decision> <text>
  local out
  out=$(off decide t1) || fail "$1: decide failed: $out"
  case "$out" in "$2: "*"$3"*) ;; *) fail "$1: expected $2 with '$3', got: $out" ;; esac
}
ticks() { # <seconds>; one reading every 5 s, the clock ending on the last
  local end=$((NOW + $1))
  while [ "$NOW" -lt "$end" ]; do NOW=$((NOW + 5)); off tick || fail "tick failed"; done
}

# --- eligibility --------------------------------------------------------------
new_home; off probe
pc 11 2 0 0 0
expect "no record" main 'eligibility was not recorded'
off record t1 never --reason 'needs Nix' >/dev/null
expect "never" main 'needs Nix'
eligible
expect "eligible on a loaded PC" offload 'memory available 11.0 GiB'
refused() { local out; if out=$(off record t2 "$@"); then fail "record accepted: $*"; fi; assert_absent "$H/data/t2/offload" "a refused record was written: $out"; }
refused eligible --project app --ram-gib 13 --reason x
refused eligible --project app --ram-gib 4 --vram-gib 11 --reason x
refused eligible --project app --reason x
refused eligible --project secret --ram-gib 4 --reason x
refused eligible --project gone --ram-gib 4 --reason x
refused never
git -C "$H/projects/app" remote set-url origin /srv/app.git
refused eligible --project app --ram-gib 4 --reason x
pass "only a recorded, GitHub-backed task inside the size limits is ever eligible"

# --- each limit of this PC ----------------------------------------------------
new_home; off probe; eligible
expect "calm" main 'this PC has room'
while read -r label mem load pm pcpu want; do
  pc "$mem" "$load" "$pm" "$pcpu" 0
  expect "$label" "$want" ''
done <<'CASES'
memory-at-limit 12 2 0 0 main
memory-below 11.9 2 0 0 offload
load-at-limit 30 12.8 0 0 main
load-above 30 12.9 0 0 offload
memory-pressure-at-limit 30 2 10 0 main
memory-pressure-above 30 2 10.1 0 offload
cpu-pressure-at-limit 30 2 0 25 main
cpu-pressure-above 30 2 0 25.1 offload
CASES
rm -rf "$H/proc/pressure" "$H/proc/vmstat"
printf 'MemAvailable: 31457280 kB\n' > "$H/proc/meminfo"; printf '2 1 1 1/1 1\n' > "$H/proc/loadavg"
expect "kernel without pressure or swap figures" main 'this PC has room'
new_home; off probe; eligible
off tick; NOW=$((T0 + 15)); pc 30 2 0 0 $((15 * 11 * 1048576 / $(getconf PAGESIZE)))
expect "swap-in 11 MiB/s over 15 s" offload 'swap-in 11 MiB/s'
pc 30 2 0 0 $((15 * 9 * 1048576 / $(getconf PAGESIZE)))
expect "swap-in 9 MiB/s" main 'this PC has room'
new_home; off probe; eligible; pc 13 2 0 0 0
expect "13 GiB" main ''
worker fresh heavy "spawn_gen=s$((T0 - 10)).1.1"
expect "13 GiB with a heavy worker 10 s old" offload 'memory available 11.0 GiB'
pass "each limit trips only past its value, and unsupported figures are ignored"

# --- smoothing and hysteresis -------------------------------------------------
new_home; eligible; ticks 30
pc 30 40 0 0 0; NOW=$((NOW + 5)); off tick; off probe
expect "one load spike inside the window" main 'this PC has room'
new_home; eligible; ticks 30; pc 30 20 0 0 0; ticks 30
pc 30 11 0 0 0; ticks 120; off probe
expect "below enter but above exit" offload 'not yet calm'
pc 30 2 0 0 0; ticks 60; off probe
expect "calm, but not for 60 s" offload 'not yet calm'
pc 30 11 0 0 0; ticks 30; pc 30 2 0 0 0; ticks 60; off probe
expect "an interruption restarts the calm time" offload 'not yet calm'
ticks 40; off probe
expect "calm for 60 s" main 'this PC has room'
pc 30 20 0 0 0; ticks 30; pc 30 2 0 0 0; NOW=$((NOW + 40)); off probe
expect "a mode nobody refreshes" main 'this PC has room'
pass "a spike is smoothed, and offload mode ends only after 60 calm seconds"

# --- the target ---------------------------------------------------------------
new_home; eligible; pc 11 2 0 0 0
expect "never read" main 'has not been read yet'
off probe; NOW=$((T0 + 30)); expect "30 s old" offload ''
NOW=$((T0 + 31)); expect "31 s old" main '31s old'
target() { local label=$1 want=$2 text=$3; shift 3; remote "$@"; off probe; expect "$label" "$want" "$text"; }
target "frozen" main 'not lent (game)' frozen game 12 1
target "closed" main 'not lent (mode-mine)' closed mode-mine 12 1
target "5 GiB" offload '' open ok 5 1
target "4 GiB" main 'only 4.00 GiB' open ok 4 1
target "load 8.9" offload '' open ok 12 8.9
target "load 9.0" main 'load 9.0' open ok 12 9.0
target "two workers" offload '' open ok 12 1 a,b
target "three workers" main 'already has 3 workers' open ok 12 1 a,b,c
mkdir -p "$H/state/offload/routed"; printf '%s\n' "$NOW" > "$H/state/offload/routed/c"
target "two workers and one on its way" main 'already has 3 workers' open ok 12 1 a,b
target "the one on its way arrived" offload '' open ok 12 1 b,c
printf 255 > "$H/remote.rc"; : > "$H/remote"; off probe
expect "unreachable" main 'unreachable'
printf 64 > "$H/remote.rc"; off probe
expect "old copy" main 'too old'
pass "a stale, closed, busy, full, or unreachable target is never used"

# --- critical, proactive, tie-break --------------------------------------------
new_home; off probe; eligible; pc 5.9 2 0 0 0
expect "critical with a target" offload 'critically loaded'
off record t1 never --reason 'needs USB' >/dev/null
expect "critical, must run here" hold 'must run here'
eligible; remote closed mode-mine 12 1; off probe
expect "critical, target closed" hold 'not lent'
pc 30 2 25.1 0 0; expect "critical memory pressure" hold 'memory pressure 25%'
pc 6 2 0 0 0; expect "6 GiB is not critical" main 'not lent'

new_home; off probe; eligible; pc 7 2 0 0 0
worker fresh heavy "spawn_gen=s$((T0 - 10)).1.1"
expect "7 GiB with a 2 GiB reserve still offloads on the enter limit" offload 'memory available 5.0 GiB'
assert_not_contains "$(off decide t1)" "critically loaded" "a reserved 5 GiB was treated as critical"
off record t1 never --reason 'needs USB' >/dev/null
expect "7 GiB with a 2 GiB reserve is not a critical hold" main 'needs USB'
pc 5.9 2 0 0 0
expect "raw 5.9 GiB holds even when a reserve is also in force" hold 'must run here'
eligible; remote open ok 12 1; off probe
expect "raw 5.9 GiB offloads as critical even with a reserve" offload 'critically loaded'

new_home; remote open ok 12 1 x; off probe; eligible
worker h1 heavy; expect "one heavy, not batch" main 'has room'
eligible --batch; expect "batch, one heavy" main 'has room'
worker h2 heavy; expect "batch, two heavy, idle target" offload 'idle'
eligible; expect "not batch, two heavy, busy target" main 'has room'
remote open ok 12 2 x; off probe; eligible --batch; expect "batch, target not idle" main 'has room'
worker h2 build; expect "batch beside a heavy build" offload 'heavy build'
eligible; remote open ok 12 5; off probe; expect "tie-break" offload 'no workers'
worker h2 build "pr=https://github.com/o/app/pull/1"; expect "a finished worker is not counted" main 'has room'
worker h2 light; expect "a light worker is not counted" main 'has room'
pass "critical pressure holds, and batch work and the tie-break follow the heavy workers"

# --- route -----------------------------------------------------------------------
# A copy of bin/ whose handoff is a stub, because the real one needs a live route.
mkdir -p "$TMP_ROOT/copy"
cp -R "$ROOT/bin" "$TMP_ROOT/copy/bin"
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexit "$(cat "%s")"\n' "$TMP_ROOT/handoff.log" "$TMP_ROOT/handoff.rc" \
  > "$TMP_ROOT/copy/bin/fm-backlog-handoff.sh"
routes() { local rc=0; off route t1 > /dev/null || rc=$?; expect_code "$2" "$rc" "$1"; }
new_home; off probe; eligible; printf 0 > "$TMP_ROOT/handoff.rc"
OFFLOAD="$TMP_ROOT/copy/bin/fm-offload.sh"
routes "route on a PC with room" 3
assert_absent "$TMP_ROOT/handoff.log" "a task that stays here was handed off"
pc 11 2 0 0 0; routes "route on a loaded PC" 0
[ "$(cat "$TMP_ROOT/handoff.log")" = 'lab t1' ] || fail "handoff was called with: $(cat "$TMP_ROOT/handoff.log")"
assert_present "$H/state/offload/routed/t1" "a routed task does not hold a place on the target"
printf 75 > "$TMP_ROOT/handoff.rc"; routes "target closed during the handoff" 75
assert_absent "$H/state/offload/routed/t1" "a refused handoff still holds a place"
off record t1 never --reason 'needs USB' >/dev/null; pc 5 2 0 0 0; routes "route under critical load" 75
OFFLOAD="$ROOT/bin/fm-offload.sh"
pass "route hands off only on offload and passes a refusal through"

# --- preemption ----------------------------------------------------------------
new_home; remote open ok 12 1 t7,t8; off probe
remote frozen game 12 1 t7,t8
off probe; NOW=$((T0 + 179)); off probe
[ ! -s "$H/state/.wake-queue" ] || fail "a freeze shorter than 3 minutes woke Firstmate"
NOW=$((T0 + 180)); off probe; NOW=$((T0 + 240)); off probe
[ "$(grep -c 'offload-preempted: lab has been frozen (game).*t7,t8' "$H/state/.wake-queue")" -eq 1 ] ||
  fail "a 3-minute freeze must wake Firstmate exactly once: $(cat "$H/state/.wake-queue")"
remote open ok 12 1 t7,t8; off probe; off probe
[ "$(grep -c 'offload-resumed.*t7,t8' "$H/state/.wake-queue")" -eq 1 ] || fail "the return was not reported exactly once"
new_home; remote closed mode-mine 12 1; off probe; NOW=$((T0 + 600)); off probe
[ ! -s "$H/state/.wake-queue" ] || fail "an empty target taken back woke Firstmate"
pass "work frozen for 3 minutes wakes Firstmate once, and once more when it resumes"

# --- configuration -------------------------------------------------------------
new_home mem_enter_gib=29; off probe; eligible; pc 28 2 0 0 0
expect "overridden limit" offload '28.0 GiB'
for bad in nonsense=1 calm_secs=soon calm_secs=1.5; do
  new_home "$bad"
  if off decide t1 >/dev/null; then fail "config accepted $bad"; fi
done
new_home; rm "$H/config/offload"; expect "not configured" main 'not configured'
pass "limits come from config/offload, a bad line is an error, and no file means off"

# --- sampler --------------------------------------------------------------------
new_home; NOW=''; touch "$H/state/.last-watcher-beat"
off sampler > /dev/null & S=$!
for _ in $(seq 1 100); do [ -s "$H/state/offload/remote" ] && [ -s "$H/state/offload/mode" ] && break; sleep 0.1; done
assert_present "$H/state/offload/remote" "the sampler never read the target"
off sampler || fail "a second sampler must leave quietly"
rm "$H/config/offload"
for _ in $(seq 1 150); do kill -0 "$S" 2>/dev/null || break; sleep 0.1; done
! kill -0 "$S" 2>/dev/null || { kill "$S"; fail "the sampler outlived its configuration"; }
wait "$S" 2>/dev/null || true
pass "one sampler runs and stops with its configuration"
