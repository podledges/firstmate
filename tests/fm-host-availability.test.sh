#!/usr/bin/env bash
# The lent-host gate at the real remote entrypoint, driven by fixture state files.
#
# Every case runs bin/fm-remote-entrypoint.sh as sshd would, against a tracked
# fixture checkout, and proves what ran from a marker the command leaves behind:
#   1. no availability link: commands run exactly as on an ungated host.
#   2. effective=open runs; frozen, closed, stale, future, broken, unreadable,
#      and dangling states run nothing, say host-unavailable, and exit 69.
#   3. the doctor is refused too, so no repair can restart a host taken back.
#   4. status and yield answer in every state, and yield passes no argument, so
#      this route cannot ask a host to lend itself. load answers too, with the
#      host's figures and the workers that still hold a place.
#   5. a host that closes mid-command ends the wait promptly: 69 for a read or a
#      job that never started, 255 for one that may have acted.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-host-availability)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
JOBS="$TMP_ROOT/remote-jobs"
LINK="$TMP_ROOT/etc/host-availability"
HOOK="$TMP_ROOT/etc/host-yield"
STATE_LINE="$TMP_ROOT/state"
MARKER="$TMP_ROOT/ran"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
mkdir -p "$REMOTE_ROOT/bin" "$REMOTE_HOME" "$TMP_ROOT/etc"

cleanup() {
  local pid
  pid=$(cat "$JOBS/worker.pid" 2>/dev/null || true)
  if [ -n "$pid" ]; then
    (. "$ROOT/bin/fm-remote-job-lib.sh"; fm_remote_job_stop_worker_tree "$pid") || true
  fi
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
cp "$ROOT/bin/fm-remote-entrypoint.sh" "$ROOT/bin/fm-remote-job-lib.sh" \
  "$ROOT/bin/fm-remote-job-worker.sh" "$ROOT/bin/fm-host-availability-lib.sh" \
  "$ROOT/bin/fm-host-availability.sh" "$REMOTE_ROOT/bin/"
for name in fm-probe.sh fm-remote-doctor.sh; do
  # shellcheck disable=SC2016 # The written command expands its own arguments.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$0 $*" >> "%s"\nprintf "ran\\n"\n' "$MARKER" \
    > "$REMOTE_ROOT/bin/$name"
done
# A command that starts, then never returns by itself.
for name in fm-slow.sh fm-remote-delta-read.sh; do
  printf '#!/usr/bin/env bash\nprintf started >> "%s"\nexec sleep 60\n' "$MARKER" \
    > "$REMOTE_ROOT/bin/$name"
done
chmod +x "$REMOTE_ROOT/bin"/*.sh
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" -c user.email=t@example.com -c user.name=T add .
git -C "$REMOTE_ROOT" -c user.email=t@example.com -c user.name=T commit -qm fixture

b64() { base64 | tr -d '\n'; }

entrypoint() { # <command> [args...]; sets RC
  RC=0
  FM_HOST_AVAILABILITY_LINK="$LINK" FM_HOST_YIELD_HOOK="$HOOK" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$JOBS" \
    "$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" 1 "$(printf '%s' "$REMOTE_ROOT" | b64)" \
    "$(printf '%s' "$REMOTE_HOME" | b64)" "$(printf '%s\0' "$@" | b64)" \
    < /dev/null > "$OUT" 2> "$ERR" || RC=$?
}

line() { # <effective> <reason> [updated]
  printf 'v=1 mode=lend effective=%s reason=%s power=away since=1798268300 updated=%s\n' \
    "$1" "$2" "${3:-$(date +%s)}"
}

gate() { # <state-line>; publishes it behind the link
  printf '%s' "$1" > "$STATE_LINE"
  ln -sfn "$STATE_LINE" "$LINK"
}

# Keep a state fresh while a slow command runs, as the host's own service does.
hold_open() {
  ( while [ ! -e "$TMP_ROOT/close" ]; do
      line open ok > "$STATE_LINE.tmp" && mv -f "$STATE_LINE.tmp" "$STATE_LINE"
      sleep 0.2
    done
    line frozen game > "$STATE_LINE.tmp" && mv -f "$STATE_LINE.tmp" "$STATE_LINE" ) &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  HOLDER=$!
}

expect_refused() { # <label> <effective> <reason>
  rm -f "$MARKER"
  entrypoint fm-probe.sh hello
  expect_code 69 "$RC" "$1"
  [ "$(cat "$ERR")" = "host-unavailable: effective=$2 reason=$3" ] \
    || fail "$1: refusal said '$(cat "$ERR")'"
  assert_absent "$MARKER" "$1: the command ran"
  [ ! -s "$OUT" ] || fail "$1: a refused command printed output"
}

rm -f "$LINK"
entrypoint fm-probe.sh hello
expect_code 0 "$RC" "ungated command"
assert_grep hello "$MARKER" "an ungated host did not run the command"
entrypoint fm-host-availability.sh status
expect_code 0 "$RC" "ungated status"
[ "$(cat "$OUT")" = 'effective=open reason=not-gated' ] || fail "ungated status said $(cat "$OUT")"
pass "a host with no availability link runs commands as before"

now=$(date +%s)
gate "$(line open ok)"
rm -f "$MARKER"
entrypoint fm-probe.sh hello
expect_code 0 "$RC" "open host"
assert_present "$MARKER" "an open host did not run the command"
gate "$(line open ok) future_field=x"
entrypoint fm-probe.sh hello
expect_code 0 "$RC" "open host with an unknown field"
pass "an open host runs commands and ignores fields it does not know"

gate "$(line frozen game)"; expect_refused "frozen host" frozen game
gate "$(line closed mode-mine)"; expect_refused "closed host" closed mode-mine
gate "$(line open ok $((now - 60)))"; expect_refused "stale state" closed unknown
gate "$(line open ok $((now + 600)))"; expect_refused "future state" closed unknown
gate ''; expect_refused "empty state" closed unknown
gate "$(line open ok)
$(line open ok)"; expect_refused "two-line state" closed unknown
gate "$(line open ok | sed 's/^v=1/v=2/')"; expect_refused "unknown version" closed unknown
gate "$(line OPEN ok)"; expect_refused "capitalised value" closed unknown
gate "$(line open ok) effective=open"; expect_refused "repeated key" closed unknown
gate "$(line ajar ok)"; expect_refused "unknown effective value" closed unknown
ln -sfn "$TMP_ROOT/no-such-state" "$LINK"; expect_refused "dangling link" closed unknown
ln -sfn "$TMP_ROOT/etc" "$LINK"; expect_refused "link to a directory" closed unknown
if [ "$(id -u)" -ne 0 ]; then
  gate "$(line open ok)"
  chmod 000 "$STATE_LINE"; expect_refused "unreadable state" closed unknown
  chmod 644 "$STATE_LINE"
  chmod 000 "$TMP_ROOT/etc"; expect_refused "unsearchable link folder" closed unknown
  chmod 755 "$TMP_ROOT/etc"
fi
pass "frozen, closed, stale, and broken states run nothing and exit 69"

gate "$(line closed mode-mine)"
for flag in '' --fix; do
  rm -f "$MARKER"
  entrypoint fm-remote-doctor.sh ${flag:+"$flag"}
  expect_code 69 "$RC" "doctor $flag on a closed host"
  assert_absent "$MARKER" "the doctor $flag ran on a host its owner took back"
done
pass "a closed host refuses the readiness check and its repair"

cat > "$HOOK" <<SH
#!/usr/bin/env bash
printf 'argc=%s\n' "\$#" >> "$TMP_ROOT/hook.log"
exit 7
SH
chmod +x "$HOOK"
for state in "$(line open ok)" "$(line frozen game)" "$(line closed mode-mine)"; do
  gate "$state"
  entrypoint fm-host-availability.sh status
  expect_code 0 "$RC" "status"
  [ "$(cat "$OUT")" = "$state" ] || fail "status did not print the state line"
  : > "$TMP_ROOT/hook.log"
  entrypoint fm-host-availability.sh yield
  expect_code 7 "$RC" "yield must exit with the hook's own status"
  [ "$(cat "$TMP_ROOT/hook.log")" = argc=0 ] || fail "yield passed the hook an argument"
done
gate broken
entrypoint fm-host-availability.sh status
[ "$RC:$(cat "$OUT")" = '0:effective=closed reason=unknown' ] || fail "status on a broken state said $RC $(cat "$OUT")"
pass "status and yield answer in every state"

mkdir -p "$REMOTE_HOME/state"
printf 'kind=ship\n' > "$REMOTE_HOME/state/busy-1.meta"
printf 'kind=ship\npr=https://github.com/o/r/pull/1\n' > "$REMOTE_HOME/state/done-1.meta"
printf 'kind=secondmate\n' > "$REMOTE_HOME/state/mate-1.meta"
for state in "$(line open ok)" "$(line frozen game)"; do
  gate "$state"
  entrypoint fm-host-availability.sh load
  expect_code 0 "$RC" "load"
  [ "$(sed -n 1p "$OUT")" = "$state" ] || fail "load did not print the state line first"
  sed -n 2p "$OUT" | grep -Eq '^load (mem_available_kib=[0-9]+ load1=[0-9.]+ )?ids=busy-1$' ||
    fail "load said: $(cat "$OUT")"
done
rm -rf "$REMOTE_HOME/state"
pass "load reports the host's figures and its working workers in every state"

# Turning lending on is not something this route can say.
gate "$(line closed mode-mine)"
: > "$TMP_ROOT/hook.log"
for args in lend 'yield lend' 'yield --lend' open work; do
  # shellcheck disable=SC2086 # deliberate splitting into argv words
  entrypoint fm-host-availability.sh $args
  expect_code 69 "$RC" "'$args' on a closed host"
done
gate "$(line open ok)"
for args in lend 'yield lend'; do
  rc=0
  # shellcheck disable=SC2086 # deliberate splitting into argv words
  FM_HOST_YIELD_HOOK="$HOOK" "$ROOT/bin/fm-host-availability.sh" $args >/dev/null 2>&1 || rc=$?
  expect_code 64 "$rc" "'$args' is not a verb"
done
[ ! -s "$TMP_ROOT/hook.log" ] || fail "a request to lend reached the host's hook"
rm -f "$HOOK"
entrypoint fm-host-availability.sh yield
expect_code 1 "$RC" "yield without a hook"
pass "the route can give the host back and has no way to ask it to lend"

close_midway() { # <label> <expected-rc> <command>
  local started=$SECONDS
  rm -f "$MARKER" "$TMP_ROOT/close"
  gate "$(line open ok)"
  hold_open
  ( for _ in $(seq 1 600); do [ -s "$MARKER" ] && break; sleep 0.05; done; touch "$TMP_ROOT/close" ) &
  entrypoint "$3"
  wait "$HOLDER" 2>/dev/null || true
  [ -s "$MARKER" ] || fail "$1: the command never started"
  expect_code "$2" "$RC" "$1"
  [ $((SECONDS - started)) -lt 40 ] || fail "$1: the wait outlived the host closing"
}
close_midway "a command cut off by the host closing" 255 fm-slow.sh
assert_grep 'completion is unknown' "$ERR" "a cut-off command was not reported as unknown"
close_midway "a read cut off by the host closing" 69 fm-remote-delta-read.sh
assert_grep 'host-unavailable: effective=frozen reason=game' "$ERR" "a cut-off read did not name the state"
pass "a host that closes mid-command ends the wait without claiming a result"
