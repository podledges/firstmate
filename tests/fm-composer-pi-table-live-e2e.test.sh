#!/usr/bin/env bash
# tests/fm-composer-pi-table-live-e2e.test.sh - the live guard for a table
# drawn above pi's composer (live-harness-optin family).
#
# Pi renders a Markdown table with box-drawing borders and a divider between
# every row. The shared classifier (bin/fm-composer-lib.sh) cannot read that as
# a composer box, and used to let it hide the idle composer underneath, which
# left a finished worker without its steering doorbell. Both the table and the
# composer are vendor-rendered, so this guard opens the INSTALLED pi on a
# synthetic saved session whose last reply holds a table, and requires the
# cursorless styled read that Herdr uses to reach `empty`, then `pending` once
# a draft is typed. It covers a whole table and one cut off by the top of the
# screen, and fails naming pi and `pi --version`.
#
# Token-free: the draft is never submitted. Pi runs under a disposable
# PI_CODING_AGENT_DIR with discovery off, so it never touches ~/.pi.
# Default-on wherever pi and tmux are installed; FM_COMPOSER_PI_TABLE_LIVE=1
# forces it and =0 disables it. Refresh docs/verification/runtime-backends.md
# ("Composer classification matrix") from its output after a pi upgrade.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_COMPOSER_PI_TABLE_LIVE pi tmux

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"

SOCKET="fm-pi-table-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-pi-table-live.XXXXXX")
CHECKED=0

cleanup() {
  tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -rf -- "$LAB"
}
trap cleanup EXIT
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

VERSION=$(pi --version 2>&1 | head -1)
[ -n "$VERSION" ] || VERSION='version-unknown'
mkdir -p "$LAB/agent" "$LAB/work"

write_session() {  # <file> <table-rows>
  local rows='' i=0 stamp='2026-01-01T00:00:00.000Z'
  while [ "$i" -lt "$2" ]; do
    rows="$rows| item $i | ready |\\n"
    i=$((i + 1))
  done
  {
    printf '{"type":"session","version":3,"id":"00000000-0000-4000-8000-%012d","timestamp":"%s","cwd":"%s"}\n' \
      "$2" "$stamp" "$LAB/work"
    printf '{"type":"message","id":"a1","parentId":null,"timestamp":"%s","message":{"role":"user","content":[{"type":"text","text":"show a table"}],"timestamp":1}}\n' "$stamp"
    printf '{"type":"message","id":"a2","parentId":"a1","timestamp":"%s","message":{"role":"assistant","content":[{"type":"text","text":"| Item | State |\\n|---|---|\\n%s\\nDone."}],"api":"openai-completions","provider":"none","model":"none","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"totalTokens":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","timestamp":2}}\n' \
      "$stamp" "$rows"
  } > "$1"
}

CAPS=$'styled=1\ncursor=0\nidentity=1'
SCREEN=
VERDICT=
wait_verdict() {  # <session> <want>
  local i=0
  while [ "$i" -lt 30 ]; do
    SCREEN=$(tmux -L "$SOCKET" capture-pane -ep -t "$1" 2>/dev/null)
    VERDICT=$(fm_composer_classify_screen "$CAPS" "$SCREEN" '' $'pi\tidle')
    # The composer can be drawn before the session history is.
    case "$VERDICT:$SCREEN" in "$2":*'┴'*) return 0 ;; esac
    i=$((i + 1))
    sleep 1
  done
  printf '%s\n' "$SCREEN" | fm_composer_strip_ansi | sed 's/^/#   /' >&2
  return 1
}

check_table() {  # <name> <table-rows> <whole|cut>
  local name=$1 top=absent
  write_session "$LAB/$name.jsonl" "$2"
  tmux -L "$SOCKET" new-session -d -s "$name" -x 80 -y 45 -c "$LAB/work" \
    env PI_CODING_AGENT_DIR="$LAB/agent" pi --offline --no-extensions --no-skills \
    --no-prompt-templates --no-context-files --session "$LAB/$name.jsonl" \
    || fail "pi ($VERSION): could not launch in the isolated tmux server"
  wait_verdict "$name" empty \
    || fail "pi ($VERSION): $name above an idle composer read ${VERDICT:-nothing}, expected empty"
  # Prove the screen really holds the shape this case is about.
  case "$SCREEN" in *'┬'*) top=present ;; esac
  case "$3:$top" in
    whole:present|cut:absent) ;;
    *) fail "pi ($VERSION): $name did not render as a $3 table (top border $top)" ;;
  esac
  tmux -L "$SOCKET" send-keys -t "$name" -l 'unsent draft'
  wait_verdict "$name" pending \
    || fail "pi ($VERSION): $name above a typed draft read ${VERDICT:-nothing}, expected pending"
  tmux -L "$SOCKET" kill-session -t "$name" 2>/dev/null || true
  CHECKED=$((CHECKED + 1))
  pass "pi ($VERSION): $name above the composer reads empty when idle and pending with a draft"
}

check_table whole-table 4 whole
check_table cut-off-table 40 cut

[ "$CHECKED" -eq 2 ] || fail "live pi table guard did not check both shapes"
pass "live pi table guard verified $CHECKED live surface(s)"
