#!/usr/bin/env bash
# Verify Claude's real approval dialog and flagless resume in an isolated Herdr
# lab. A loopback Messages endpoint supplies a deterministic Bash tool request;
# Claude itself owns session restore, permission handling, rendering, and input.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

CLAUDE_BIN=${FM_HERDR_CLAUDE_BIN:-claude}
fm_live_gate default-on FM_HERDR_CLAUDE_RESUME_LIVE herdr jq python3 "$CLAUDE_BIN"
CLAUDE_BIN=$(command -v "$CLAUDE_BIN" 2>/dev/null || true)
[ -x "$LAB_HELPER" ] || fail "FM_HERDR_CLAUDE_RESUME_LIVE=1 but the Herdr lab helper is not executable at $LAB_HELPER"

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane

ORIGINAL_PATH=$PATH
SESSION=$("$LAB_HELPER" name herdr-claude-resume)
TMP_ROOT=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/fm-herdr-claude-resume.XXXXXX")
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
API_PID=''

cleanup() {
  local rc=$?
  trap - EXIT
  if ! PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION"; then
    rc=1
  fi
  if [ -n "$API_PID" ]; then
    kill "$API_PID" 2>/dev/null || true
    wait "$API_PID" 2>/dev/null || true
  fi
  fm_test_cleanup
  rm -rf "$TMP_ROOT"
  exit "$rc"
}
trap cleanup EXIT

cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
set -u
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "$SESSION" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
else
  echo "wrapper requires trailing --session $SESSION" >&2
  exit 98
fi
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "\${args[@]}"
EOF
chmod +x "$FAKEBIN/herdr"

"$LAB_HELPER" provision "$SESSION" || fail "could not provision the isolated Herdr lab"
export PATH="$FAKEBIN:$ORIGINAL_PATH"

# shellcheck source=/dev/null
. "$ROOT/bin/backends/herdr.sh"

lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }
VERSION=$(PATH="$ORIGINAL_PATH" "$CLAUDE_BIN" --version 2>/dev/null | head -1 || printf 'version-unknown')
HERDR_VER=$(PATH="$ORIGINAL_PATH" herdr --version 2>/dev/null | head -1 || printf 'herdr-unknown')
printf -v CLAUDE_LAUNCH '%q' "$CLAUDE_BIN"

# Recreate the native restore command, not the original launch argv. Use a
# disposable project, a known session id, and a marker no real task uses.
# Portable spawn tests separately verify the production settings writer.
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
resume_dir="$TMP_ROOT/resume"
resume_home="$TMP_ROOT/home"
claude_config="$TMP_ROOT/claude-config"
resume_marker="$TMP_ROOT/restart.probe"
mkdir -p "$resume_dir/.claude" "$resume_home/state" "$resume_home/config" "$claude_config"
jq -n --arg cwd "$resume_dir" '{hasCompletedOnboarding:true, projects:{($cwd):{hasTrustDialogAccepted:true}}}' \
  > "$claude_config/.claude.json"
# Acknowledge startup for the isolated, deterministic fixture profile only.
# The real approval dialog is measured below, not pre-approved here.
printf '%s\n' '{"skipDangerousModePermissionPrompt":true}' > "$claude_config/settings.json"

# Only the HTTP response is synthetic. The endpoint listens on loopback and
# can request just one fixed, harmless probe against this test's own marker.
python3 - "$TMP_ROOT/api.port" "$resume_marker" <<'PY' &
import json
import shlex
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

class Messages(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        content = body['messages'][-1]['content']
        probe = any(part.get('type') == 'text' and 'FM_APPROVAL_PROBE' in part['text']
                    for part in content) if isinstance(content, list) else 'FM_APPROVAL_PROBE' in content
        block = (dict(type='tool_use', id='toolu_fm_probe', name='Bash',
                      input=dict(command='rm -f ' + shlex.quote(sys.argv[2])))
                 if probe else dict(type='text', text='FM_RESUME_READY'))
        message = dict(type='message', id='msg_fm_probe', role='assistant', model=body['model'],
                       content=[block], stop_reason='tool_use' if probe else 'end_turn',
                       stop_sequence=None, usage=dict(input_tokens=10, output_tokens=10))
        if body.get('stream'):
            start = dict(block, **({'input': {}} if probe else {'text': ''}))
            delta = (dict(type='input_json_delta', partial_json=json.dumps(block['input']))
                     if probe else dict(type='text_delta', text=block['text']))
            events = [dict(type='message_start', message=dict(message, content=[], stop_reason=None)),
                      dict(type='content_block_start', index=0, content_block=start),
                      dict(type='content_block_delta', index=0, delta=delta),
                      dict(type='content_block_stop', index=0),
                      dict(type='message_delta', delta=dict(stop_reason=message['stop_reason'],
                           stop_sequence=None), usage=dict(output_tokens=10)),
                      dict(type='message_stop')]
            data = ''.join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in events)
            media = 'text/event-stream'
        else:
            data, media = json.dumps(message), 'application/json'
        self.send_response(200)
        self.send_header('Content-Type', media)
        self.send_header('Content-Length', str(len(data.encode())))
        self.end_headers()
        self.wfile.write(data.encode())

with HTTPServer(('127.0.0.1', 0), Messages) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
PY
API_PID=$!
for ((i=0; i<50; i++)); do
  [ ! -s "$TMP_ROOT/api.port" ] || break
  sleep 0.1
done
read -r api_port < "$TMP_ROOT/api.port" || [ -n "${api_port:-}" ] || fail "local Messages fixture did not start"
printf -v claude_config_q '%q' "$claude_config"
resume_ws=$(lab workspace create --cwd "$resume_dir" --label fm-resume-live --no-focus) \
  || fail "could not create isolated resume workspace"
resume_pane=$(jq -er '.result.root_pane.pane_id' <<< "$resume_ws") || fail "no resume pane id"
resume_workspace=$(lab pane get "$resume_pane" | jq -er '.result.pane.workspace_id') || fail "no resume workspace id"
resume_tab=$(jq -er '.result.root_pane.tab_id' <<< "$resume_ws") || fail "no resume tab id"
resume_target="$SESSION:$resume_pane"
printf -v resume_id 'ad16cb83-2206-4e57-914a-%012x' "$(( $$ * 32768 + RANDOM ))"
resume_fail() {
  lab pane read "$resume_pane" --source visible >&2 || true
  fail "Claude Code ($VERSION) on $HERDR_VER: $*"
}
resume_wait() {  # <composer verdict>
  local step
  for ((step=0; step<45; step++)); do
    [ "$(fm_backend_herdr_composer_state "$resume_target")" != "$1" ] || return 0
    sleep 1
  done
  return 1
}
resume_start() {
  local args
  printf -v args '%q ' "$@"
  lab pane run "$resume_pane" "env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT -u ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR=$claude_config_q ANTHROPIC_BASE_URL=http://127.0.0.1:$api_port ANTHROPIC_AUTH_TOKEN=fm-local-fixture CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false $CLAUDE_LAUNCH $args" >/dev/null \
    || resume_fail "could not start $*"
}
resume_submit() {
  [ "$(fm_backend_herdr_send_text_submit "$resume_target" "$1" 3 0.4 1.2)" = empty ] \
    || resume_fail "could not submit $1"
}
resume_exit() {
  resume_submit /exit
  local step
  for ((step=0; step<45; step++)); do
    if [ "$(fm_backend_herdr_agent_state "$resume_target")" = dead ]; then return 0; fi
    sleep 1
  done
  resume_fail "old Claude process did not exit before restart"
}
resume_start --dangerously-skip-permissions --model haiku --session-id "$resume_id"
resume_wait empty || resume_fail "initial bypass launch not ready"
resume_submit 'Initialize the disposable session.'
for ((i=0; i<45; i++)); do
  screen=$(lab pane read "$resume_pane" --source recent --lines 100 2>/dev/null || true)
  [[ "$screen" != *FM_RESUME_READY* ]] || break
  sleep 1
done
[ "$i" -lt 45 ] || resume_fail "initial turn did not produce a resumable session"
resume_exit

: > "$resume_marker"
probe_prompt='FM_APPROVAL_PROBE'
resume_start --resume "$resume_id"
resume_wait empty || resume_fail "flagless resume not ready"
resume_submit "$probe_prompt"
parked=''
for ((i=0; i<45; i++)); do
  parked=$(fm_backend_herdr_visible_capture "$resume_target") || parked=''
  if fm_busy_approval_prompt_parked claude <<< "$parked"; then break; fi
  [ -f "$resume_marker" ] || resume_fail "flagless control case unexpectedly executed the probe"
  sleep 1
done
[ "$i" -lt 45 ] || resume_fail "flagless control case did not show a recognized approval dialog"
# The private profile has no Herdr integration hooks. Register the actual
# running Claude pane through Herdr's own API before testing lifecycle input.
lab pane report-agent "$resume_pane" --source fm-resume-live --agent claude --state blocked >/dev/null \
  || resume_fail "could not register the running lab agent"
[ "$(fm_backend_herdr_agent_state "$resume_target")" = alive ] || resume_fail "lab agent identity is unreadable"
anchor=$(lab tab create --workspace "$resume_workspace" --cwd "$resume_dir" --label fm-resume-anchor) \
  || resume_fail "could not create an anchor tab"
anchor_tab=$(jq -er '.result.tab.tab_id' <<< "$anchor") || resume_fail "anchor tab id missing"
lab tab focus "$anchor_tab" >/dev/null || resume_fail "could not leave the approval pane unfocused"

printf '%s\n' backend=herdr endpoint_task_id=resume "window=$resume_target" \
  "herdr_session=$SESSION" "herdr_workspace_id=$resume_workspace" "herdr_tab_id=$resume_tab" \
  "herdr_pane_id=$resume_pane" harness=claude kind=ship "worktree=$resume_dir" "project=$resume_dir" \
  > "$resume_home/state/resume.meta"
ev="$ROOT/bin/fm-busy-event.sh"
gen=$("$ev" arm "$resume_home/state" resume) || resume_fail "busy record setup failed"
"$ev" apply "$resume_home/state" resume busy --gen "$gen" --source claude-hook --event user-prompt-submit \
  || resume_fail "busy record update failed"
[ "$(fm_busy_classify herdr "$resume_target" claude resume "$resume_home/state" "$parked")" = 'unknown approval-prompt' ] \
  || resume_fail "the real dialog did not override the open busy record"
control() { FM_HOME="$resume_home" "$ROOT/bin/fm-control.sh" resume "$@" 2>&1; }
for verb in interrupt exit relaunch; do
  args=()
  [ "$verb" != relaunch ] || args=(--note 'disposable resume probe')
  out=$(control "$verb" "${args[@]}"); rc=$?
  [ "$rc" = 4 ] && [[ "$out" == *safety=composer-pending* ]] || resume_fail "$verb did not refuse: $out"
done
out=$(control dismiss-prompt) || resume_fail "$out"
[[ "$out" == 'prompt-dismissed resume '* ]] && [ -f "$resume_marker" ] \
  || resume_fail "dismissal did not clear the composer without running the tool: $out"
pass "live Claude ($VERSION) on $HERDR_VER: flagless resume parks on approval, is not busy, and Escape clears the prompt without running the tool"
resume_exit

printf '%s\n' '{"permissions":{"defaultMode":"bypassPermissions"}}' > "$resume_dir/.claude/settings.local.json"
resume_start --resume "$resume_id"
resume_wait empty || resume_fail "resume with durable posture not ready"
resume_submit "$probe_prompt"
for ((i=0; i<45; i++)); do
  [ -e "$resume_marker" ] || break
  sleep 1
done
[ ! -e "$resume_marker" ] || resume_fail "flagless resume with local bypass posture did not run the probe"
pass "live Claude ($VERSION) on $HERDR_VER: flagless resume honors the bypass posture in worker-local settings"
