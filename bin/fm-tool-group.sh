#!/usr/bin/env bash
# fm-tool-group.sh - act on a named group of watched tools.
#
# Usage:
#   fm-tool-group.sh list
#   fm-tool-group.sh update <group>
#   fm-tool-group.sh scan
#   fm-tool-group.sh triggers status
#   fm-tool-group.sh triggers install
#   fm-tool-group.sh triggers remove
#   fm-tool-group.sh --help
#
# The groups live in config/watched-tools.json beside the tools they hold, and
# fm-tool-registry-lib.sh is the single reader of that file. Adding a tool to a
# group is one entry in the group's own tools list, and renaming a group is one
# edit of its name; nothing here or in any other script spells a group name.
#
# `update` runs every member's declared update command, in the order the group
# declares them, and asks nothing per tool. It reports per tool what moved, what
# did not, and what it refused to touch, and one tool's failure never ends the
# run: the rest of the group is still updated and the whole outcome is reported
# at the end. Only the named group is touched, so a tool in another group or at
# the top level is never updated as a side effect.
#
# A tool may declare restart and verify beside its update command, because
# installing a new build is not the same as running it: a service keeps serving
# the old build until it is restarted, and an update that did not take effect is
# the exact condition this tooling exists to catch. So the run is update, then
# restart if declared, then verify if declared, and a restart or a verification
# that fails makes that tool a failure however well the install itself went.
#
# A skip and a failure are kept apart, in the report and in the exit status. A
# tool with no update mechanism is a deliberate design choice of the registry,
# not something that went wrong, so it is named as a skip, counted as one, and
# never makes the run exit non-zero; a routine that reports failure on every run
# teaches the operator to ignore it.
#
# Refusing is the default for anything this command cannot do honestly:
#
#   - A tool with no update.run is skipped, named, with the reason. Guessing an
#     update mechanism from a tool's name or install location is how a version
#     manager's copy gets clobbered, which is the failure the watched tool check
#     exists to catch.
#   - A tool whose git.repo is this firstmate installation is refused outright.
#     /updatefirstmate owns updating firstmate and has guards this command does
#     not, and the refusal is on the resolved path rather than on a name, so
#     renaming the entry cannot get around it.
#
# `scan` is the entry point the triggers call: one full sweep of the reporting
# check with the bounds that exist only for the watcher stood down, because a
# trigger firing is itself the decision that now is the time to look. The check
# owns the sweep, the report and the notification; this command only decides
# when it runs.
#
# `triggers` installs what config/watched-tools.json declares, as systemd user
# units, and nothing is hardcoded about which trigger is the right one:
#
#   daily        a timer, so a scan does not depend on the captain restarting
#                anything.
#   herdr-start  a path unit on the herdr server's own socket, which herdr
#                creates when its server starts. Nothing is added to herdr, and
#                nothing here starts, stops or restarts it.
#
# Nothing is attached to Windows logon.
set -u
export LC_ALL=C
export GIT_TERMINAL_PROMPT=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/watched-tools.json"
CHECK_BIN="$SCRIPT_DIR/fm-tool-update-check.sh"

# One tool's update may fetch and install a whole toolchain, so the bound is
# generous; it exists so a prompt or a hung network cannot wedge the run, not to
# make updates hurry.
UPDATE_TIMEOUT_SECS=${FM_TOOL_UPDATE_RUN_SECS:-600}
# Reading a version back is the same cheap probe the check makes, and asking a
# restarted service whether it is up is a probe of exactly that kind.
VERSION_TIMEOUT_SECS=${FM_TOOL_UPDATE_VERSION_SECS:-15}
# fm_run_timed treats a non-positive bound as no bound, so neither may be 0.
case "$UPDATE_TIMEOUT_SECS" in
  ''|*[!0-9]*|0)
    printf 'fm-tool-group: FM_TOOL_UPDATE_RUN_SECS must be a whole number of seconds above zero\n' >&2
    exit 2
    ;;
esac
case "$VERSION_TIMEOUT_SECS" in
  ''|*[!0-9]*|0)
    printf 'fm-tool-group: FM_TOOL_UPDATE_VERSION_SECS must be a whole number of seconds above zero\n' >&2
    exit 2
    ;;
esac

# The sweep a trigger fires is not a watcher poll. The check's defaults are sized
# for a watcher that runs it as a direct child and kills it at FM_CHECK_TIMEOUT,
# and the check cuts any budget that bound cannot hold. A trigger-fired sweep has
# no such parent, so it is given the whole-sweep and per-probe room a registry of
# real tools needs: 120s total, 10s per probe, both inside the check's own
# validated ranges. The watcher bound is raised with them, because leaving it at
# its default would silently cut the 120s back to 27s and add a cut line to every
# triggered scan.
SCAN_BUDGET_SECS=120
SCAN_PROBE_SECS=10
SCAN_CHECK_TIMEOUT_SECS=180

UNIT_DIR="${FM_SYSTEMD_USER_DIR_OVERRIDE:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
SCAN_SERVICE=fm-tool-update-scan.service
SCAN_TIMER=fm-tool-update-scan.timer
SCAN_HERDR_PATH=fm-tool-update-scan-herdr.path

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-tool-registry-lib.sh
. "$SCRIPT_DIR/fm-tool-registry-lib.sh"

usage() {
  cat <<'EOF'
Usage:
  fm-tool-group.sh list                list the groups and their tools
  fm-tool-group.sh update <group>      update every tool in one group, asking nothing per tool
  fm-tool-group.sh scan                run one watched-tool sweep now (what the triggers call)
  fm-tool-group.sh triggers status     show which declared triggers are installed
  fm-tool-group.sh triggers install    install the triggers config/watched-tools.json declares
  fm-tool-group.sh triggers remove     remove the installed triggers
  fm-tool-group.sh --help              print this help

Groups and triggers are read from config/watched-tools.json (local, gitignored).
See docs/configuration.md for the schema.

Exit status for update: 0 when every tool in the group was updated, already
current, or deliberately skipped for having no update mechanism; 1 when any tool
failed its update, restart, or verification, or was refused.

Environment:
  FM_TOOL_UPDATE_RUN_SECS       Bound on one tool's update or restart command (default 600).
  FM_TOOL_UPDATE_VERSION_SECS   Bound on one version probe or update verification (default 15).
EOF
}

die() {
  printf 'fm-tool-group: %s\n' "$1" >&2
  exit 1
}

die_usage() {
  printf 'fm-tool-group: %s\n' "$1" >&2
  usage >&2
  exit 2
}

require_config() {
  [ -f "$CONFIG" ] || die "no watched tool registry at $CONFIG"
  fm_tool_registry_validate "$CONFIG" || die "$CONFIG_PROBLEM ($CONFIG)"
}

# The repository this firstmate installation runs from, resolved, so a watched
# git entry pointing at it is recognised however it is spelled.
firstmate_repo_path() {
  (CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)
}

resolved_path() {
  (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P)
}

# --- list -------------------------------------------------------------------

action_list() {
  local group name record_group printed=0
  require_config
  while IFS= read -r group; do
    [ -n "$group" ] || continue
    printed=1
    printf '%s\n' "$group"
    while IFS=$FIELD_SEP read -r name _ _ _ _ _ _ _ record_group update_run _; do
      [ "$record_group" = "$group" ] || continue
      if [ -n "$update_run" ]; then
        printf '  %s (update: %s)\n' "$name" "$update_run"
      else
        printf '  %s (no update mechanism configured)\n' "$name"
      fi
    done < <(fm_tool_registry_records "$CONFIG")
  done < <(fm_tool_registry_group_names "$CONFIG")
  [ "$printed" = 1 ] || printf 'no groups are configured\n'
  return 0
}

# --- update -----------------------------------------------------------------

# The version PATH resolves right now, or the empty string when the tool will not
# say. Only used to report what moved, never to decide whether to update.
tool_version() {
  local command_name=$1 args_joined=$2 out
  command -v "$command_name" >/dev/null 2>&1 || return 0
  # shellcheck disable=SC2086  # deliberate split on validated space-free tokens
  out=$(fm_run_timed "$VERSION_TIMEOUT_SECS" "$command_name" $args_joined 2>&1) || true
  printf '%s' "$out" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
}

# One declared step of one tool's update, bounded, with the reason reported
# here: a step that never finished and a step that refused are different
# repairs, and naming the step that failed is what tells the operator which.
run_update_step() {
  local name=$1 label=$2 bound=$3
  shift 3
  local status
  fm_run_timed "$bound" "$@" >/dev/null 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    printf '  %s failed: its %s did not finish within %ss\n' "$name" "$label" "$bound"
    return 1
  fi
  if [ "$status" -ne 0 ]; then
    printf '  %s failed: its %s exited %s\n' "$name" "$label" "$status"
    return 1
  fi
  return 0
}

action_update() {
  local want=$1
  local name command_name args_joined repo record_group update_run
  local update_restart update_verify
  local before after failures=0 skipped=0 acted=0 fm_repo repo_resolved

  require_config
  fm_tool_registry_has_group "$CONFIG" "$want" \
    || die "no group named $want in $CONFIG"

  fm_repo=$(firstmate_repo_path)

  printf 'updating group %s\n' "$want"
  while IFS=$FIELD_SEP read -r name command_name args_joined _ _ repo _ _ record_group update_run _ update_restart update_verify; do
    # Only this group. A tool outside it is never touched, whatever it declares.
    [ "$record_group" = "$want" ] || continue
    acted=1

    if [ -n "$repo" ]; then
      repo_resolved=$(resolved_path "$repo")
      if [ -n "$fm_repo" ] && [ -n "$repo_resolved" ] && [ "$repo_resolved" = "$fm_repo" ]; then
        printf '  %s refused: firstmate updates itself through /updatefirstmate, not this command\n' "$name"
        failures=$((failures + 1))
        continue
      fi
    fi

    if [ -z "$update_run" ]; then
      printf '  %s skipped: no update mechanism is configured, so there is nothing safe to run\n' "$name"
      skipped=$((skipped + 1))
      continue
    fi

    before=
    [ -z "$command_name" ] || before=$(tool_version "$command_name" "$args_joined")

    # shellcheck disable=SC2086  # deliberate split on validated space-free tokens
    if ! run_update_step "$name" 'update command' "$UPDATE_TIMEOUT_SECS" $update_run; then
      failures=$((failures + 1))
      continue
    fi

    # Installed is not running. A service keeps serving the build it started
    # with, so a declared restart is part of the update rather than a step after
    # it, and the version read back below is read from what is running now.
    # shellcheck disable=SC2086  # deliberate split on validated space-free tokens
    if [ -n "$update_restart" ] \
      && ! run_update_step "$name" 'restart' "$UPDATE_TIMEOUT_SECS" $update_restart; then
      failures=$((failures + 1))
      continue
    fi

    # shellcheck disable=SC2086  # deliberate split on validated space-free tokens
    if [ -n "$update_verify" ] \
      && ! run_update_step "$name" 'verification' "$VERSION_TIMEOUT_SECS" $update_verify; then
      failures=$((failures + 1))
      continue
    fi

    after=
    [ -z "$command_name" ] || after=$(tool_version "$command_name" "$args_joined")

    if [ -z "$before" ] && [ -z "$after" ]; then
      printf '  %s updated, version not reported\n' "$name"
    elif [ "$before" = "$after" ]; then
      printf '  %s already current at %s\n' "$name" "$after"
    else
      printf '  %s %s -> %s\n' "$name" "${before:-unknown}" "${after:-unknown}"
    fi
  done < <(fm_tool_registry_records "$CONFIG")

  [ "$acted" = 1 ] || die "group $want has no tools"

  if [ "$failures" -gt 0 ]; then
    printf '%s of group %s needed attention, %s skipped\n' "$failures" "$want" "$skipped" >&2
    return 1
  fi
  printf 'group %s is up to date, %s skipped\n' "$want" "$skipped"
  return 0
}

# --- scan -------------------------------------------------------------------

action_scan() {
  [ -x "$CHECK_BIN" ] || die "no watched tool check at $CHECK_BIN"
  # The cadence gate exists to keep the watcher's frequent polls cheap. A trigger
  # fires because something decided now is the moment to look, so the sweep must
  # actually run rather than be suppressed by a poll minutes earlier. The sweep
  # budget is a watcher-only constraint of the same kind: a sweep cut short
  # reports a published-version source as unanswered and never reports the tool
  # as behind, so the group falls behind and nothing says so.
  FM_TOOL_UPDATE_INTERVAL=0 \
    FM_TOOL_UPDATE_BUDGET_SECS=$SCAN_BUDGET_SECS \
    FM_TOOL_UPDATE_PROBE_SECS=$SCAN_PROBE_SECS \
    FM_CHECK_TIMEOUT=$SCAN_CHECK_TIMEOUT_SECS \
    "$CHECK_BIN" check
}

# --- triggers ---------------------------------------------------------------

herdr_socket() {
  fm_tool_registry_trigger "$CONFIG" herdr-start socket "$HOME/.config/herdr/herdr.sock"
}

daily_at() {
  fm_tool_registry_trigger "$CONFIG" daily at '09:00'
}

# The PATH the install ran with is written into the unit rather than left to
# systemd's own. A user service starts with a minimal PATH that does not include
# a per-user package manager's bin directory, so a watched tool installed there
# would be reported as missing from PATH on every scheduled scan while being
# perfectly present in every shell the captain uses. Recording the PATH makes the
# scan see what the operator sees, and leaves it visible in the unit rather than
# guessed from a list of likely directories.
scan_service_content() {
  printf '%s\n' \
    '[Unit]' \
    'Description=Firstmate watched tool update scan' \
    '' \
    '[Service]' \
    'Type=oneshot' \
    "Environment=\"FM_HOME=$FM_HOME\"" \
    "Environment=\"PATH=$PATH\"" \
    "ExecStart=$SCRIPT_DIR/fm-tool-group.sh scan"
}

scan_timer_content() {
  printf '%s\n' \
    '[Unit]' \
    'Description=Firstmate watched tool update scan, daily' \
    '' \
    '[Timer]' \
    "OnCalendar=*-*-* $(daily_at):00" \
    'Persistent=true' \
    'AccuracySec=1min' \
    "Unit=$SCAN_SERVICE" \
    '' \
    '[Install]' \
    'WantedBy=timers.target'
}

# A path unit rather than anything inside herdr: herdr creates this socket when
# its server starts, so watching the socket is watching the server start without
# adding a step to herdr or depending on herdr growing a hook.
scan_herdr_path_content() {
  printf '%s\n' \
    '[Unit]' \
    'Description=Firstmate watched tool update scan, when the herdr server starts' \
    '' \
    '[Path]' \
    "PathExists=$(herdr_socket)" \
    "Unit=$SCAN_SERVICE" \
    '' \
    '[Install]' \
    'WantedBy=paths.target'
}

write_unit() {
  local name=$1 content=$2
  mkdir -p "$UNIT_DIR" || return 1
  printf '%s\n' "$content" > "$UNIT_DIR/$name" || return 1
  return 0
}

systemctl_user() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl --user "$@"
}

action_triggers_install() {
  local installed=0
  require_config
  command -v systemctl >/dev/null 2>&1 \
    || die 'systemctl is not available, so the triggers cannot be installed here'

  write_unit "$SCAN_SERVICE" "$(scan_service_content)" \
    || die "could not write $UNIT_DIR/$SCAN_SERVICE"

  if fm_tool_registry_trigger_enabled "$CONFIG" daily; then
    write_unit "$SCAN_TIMER" "$(scan_timer_content)" \
      || die "could not write $UNIT_DIR/$SCAN_TIMER"
    installed=1
  else
    rm -f -- "$UNIT_DIR/$SCAN_TIMER"
  fi

  if fm_tool_registry_trigger_enabled "$CONFIG" herdr-start; then
    write_unit "$SCAN_HERDR_PATH" "$(scan_herdr_path_content)" \
      || die "could not write $UNIT_DIR/$SCAN_HERDR_PATH"
    installed=1
  else
    rm -f -- "$UNIT_DIR/$SCAN_HERDR_PATH"
  fi

  systemctl_user daemon-reload || die 'could not reload the user service manager'

  if fm_tool_registry_trigger_enabled "$CONFIG" daily; then
    systemctl_user enable --now "$SCAN_TIMER" >/dev/null 2>&1 \
      || die "could not enable $SCAN_TIMER"
    printf 'installed: %s at %s daily\n' "$SCAN_TIMER" "$(daily_at)"
  else
    systemctl_user disable --now "$SCAN_TIMER" >/dev/null 2>&1 || true
  fi

  if fm_tool_registry_trigger_enabled "$CONFIG" herdr-start; then
    systemctl_user enable --now "$SCAN_HERDR_PATH" >/dev/null 2>&1 \
      || die "could not enable $SCAN_HERDR_PATH"
    printf 'installed: %s watching %s\n' "$SCAN_HERDR_PATH" "$(herdr_socket)"
  else
    systemctl_user disable --now "$SCAN_HERDR_PATH" >/dev/null 2>&1 || true
  fi

  if [ "$installed" = 0 ]; then
    printf 'no triggers are declared, so nothing is scheduled\n'
  fi
  return 0
}

action_triggers_remove() {
  command -v systemctl >/dev/null 2>&1 \
    || die 'systemctl is not available, so there are no triggers to remove here'
  systemctl_user disable --now "$SCAN_TIMER" >/dev/null 2>&1 || true
  systemctl_user disable --now "$SCAN_HERDR_PATH" >/dev/null 2>&1 || true
  rm -f -- "$UNIT_DIR/$SCAN_TIMER" "$UNIT_DIR/$SCAN_HERDR_PATH" "$UNIT_DIR/$SCAN_SERVICE"
  systemctl_user daemon-reload >/dev/null 2>&1 || true
  printf 'removed: the watched tool scan triggers\n'
  return 0
}

action_triggers_status() {
  local unit state
  require_config
  for unit in "$SCAN_TIMER" "$SCAN_HERDR_PATH"; do
    case "$unit" in
      "$SCAN_TIMER") fm_tool_registry_trigger_enabled "$CONFIG" daily || continue ;;
      "$SCAN_HERDR_PATH") fm_tool_registry_trigger_enabled "$CONFIG" herdr-start || continue ;;
    esac
    if [ ! -f "$UNIT_DIR/$unit" ]; then
      printf '%s declared, not installed\n' "$unit"
      continue
    fi
    state=$(systemctl_user is-active "$unit" 2>/dev/null) || state=unknown
    printf '%s declared, installed, %s\n' "$unit" "$state"
  done
  return 0
}

action_triggers() {
  case "${1:-status}" in
    status) action_triggers_status ;;
    install) action_triggers_install ;;
    remove) action_triggers_remove ;;
    *) die_usage "unknown triggers action: $1" ;;
  esac
}

case "${1:-}" in
  list) action_list ;;
  update)
    [ "$#" -eq 2 ] || die_usage 'update needs exactly one group name'
    action_update "$2"
    ;;
  scan) action_scan ;;
  triggers)
    shift
    action_triggers "$@"
    ;;
  -h|--help) usage ;;
  '') die_usage 'an action is required' ;;
  *) die_usage "unknown action: $1" ;;
esac
