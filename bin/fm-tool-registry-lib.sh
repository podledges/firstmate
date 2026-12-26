#!/usr/bin/env bash
# fm-tool-registry-lib.sh - read and validate config/watched-tools.json.
#
# Sourced, never executed. It is the single owner of how the watched tool
# registry is located, validated, and flattened into records, so the reporting
# check and the group update command cannot drift into two readings of one file.
# docs/configuration.md owns the schema that this file enforces.
#
# A tool may sit at the top level, exactly as it always has, or inside a named
# group. Grouping is what the notification and the group update act on, and it is
# the only opt-in they have: a registry with no groups behaves exactly as it did
# before groups existed, raises no notification, and has nothing for the group
# update to act on.
#
# Group membership is nesting rather than a per-tool label, because the two edits
# that have to stay cheap pull in opposite directions. Adding a tool to a group is
# one short entry in one place, and renaming a group is one edit of one string
# that no tool entry repeats.
#
# Records are a flat stream so callers stay shell-simple. Fields are joined with
# the unit separator rather than a tab, because tab is IFS whitespace and `read`
# would collapse the empty fields that an optional key leaves behind.

# Field order is a contract between this file and every caller that reads a
# record. Append-only: a caller reading the first eight fields must keep working.
#
#   1 name  2 command  3 version_args  4 announce_pattern  5 announce_args
#   6 git.repo  7 git.remote  8 git.branch  9 group  10 update.run
#   11 latest.run  12 update.restart  13 update.verify
FIELD_SEP=$(printf '\037')

# Set by fm_tool_registry_validate when it refuses, read by callers for the
# message they print. Cleared on success.
CONFIG_PROBLEM=

# jq can check that an announce_pattern is a non-empty single-line string, but
# only grep can say whether it compiles as an extended regular expression. A
# pattern grep refuses would silently disable that tool's update source, which is
# the exact failure the watched tool check exists to prevent.
announce_pattern_usable() {
  local pattern=$1 status
  printf '%s' '' | grep -qE -- "$pattern" 2>/dev/null
  status=$?
  [ "$status" -le 1 ]
}

# Deliberately separate from fm_tool_registry_validate, and asked only by arm.
# Arming is a deliberate operator action that should fail loudly, but a sweep must
# not treat one tool's unusable pattern as a reason to stop watching every other
# tool: that would let a one character typo turn the PATH skew detector off. The
# sweep reports this per tool instead.
config_announce_patterns_usable() {
  local name announce
  while IFS=$FIELD_SEP read -r name _ _ announce _; do
    [ -n "$announce" ] || continue
    if ! announce_pattern_usable "$announce"; then
      CONFIG_PROBLEM="tool $name announce_pattern is not a usable extended regular expression"
      return 1
    fi
  done < <(fm_tool_registry_records "$1")
  return 0
}

# fm_tool_registry_validate <config-path>
#
# Every refusal names the one problem it found, because an operator fixes a
# registry one problem at a time and a list of cascading complaints hides which
# edit to make.
fm_tool_registry_validate() {
  local config=$1 problem status
  if ! command -v jq >/dev/null 2>&1; then
    CONFIG_PROBLEM='jq is required to read the watched tool registry'
    return 1
  fi
  problem=$(jq -r '
    def tool_problem($t):
      if ($t | type) != "object" then "every entry in tools must be an object"
      elif ($t.name | type) != "string" or ($t.name | length) == 0 then "every tool needs a non-empty name"
      elif ($t.name | test("^[A-Za-z0-9._+-]+$") | not) then "tool name \($t.name) may use only letters, digits, dot, underscore, plus, and dash"
      elif ($t | has("command") | not) and ($t | has("git") | not) then "tool \($t.name) needs command, git, or both"
      elif ($t | has("command")) and (($t.command | type) != "string" or ($t.command | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) command must be a bare executable name"
      elif ($t | has("version_args")) and (($t.version_args | type) != "array" or ($t.version_args | length) == 0) then "tool \($t.name) version_args must be a non-empty array"
      elif ($t | has("version_args")) and ([$t.version_args[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:-]+$") | not))] | length) > 0 then "tool \($t.name) version_args must be simple flag strings without spaces"
      elif ($t | has("announce_pattern")) and (($t.announce_pattern | type) != "string" or ($t.announce_pattern | length) == 0 or ($t.announce_pattern | test("[[:cntrl:]]"))) then "tool \($t.name) announce_pattern must be a non-empty single-line string"
      elif ($t | has("announce_pattern")) and (($t | has("command")) | not) then "tool \($t.name) announce_pattern needs command"
      elif ($t | has("announce_args")) and (($t.announce_args | type) != "array" or ($t.announce_args | length) == 0) then "tool \($t.name) announce_args must be a non-empty array"
      elif ($t | has("announce_args")) and ([$t.announce_args[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:-]+$") | not))] | length) > 0 then "tool \($t.name) announce_args must be simple flag strings without spaces"
      elif ($t | has("announce_args")) and (($t | has("announce_pattern")) | not) then "tool \($t.name) announce_args needs announce_pattern"
      elif ($t | has("update")) and (($t.update | type) != "object") then "tool \($t.name) update must be an object"
      elif ($t | has("update")) and (($t.update.run | type) != "array" or ($t.update.run | length) == 0) then "tool \($t.name) update.run must be a non-empty array"
      elif ($t | has("update")) and (($t.update.run[0] | type) != "string" or ($t.update.run[0] | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) update.run must start with a bare executable name"
      elif ($t | has("update")) and ([$t.update.run[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:@~-]+$") | not))] | length) > 0 then "tool \($t.name) update.run must be simple arguments without spaces"
      elif ($t | has("update")) and ($t.update | has("restart")) and (($t.update.restart | type) != "array" or ($t.update.restart | length) == 0) then "tool \($t.name) update.restart must be a non-empty array"
      elif ($t | has("update")) and ($t.update | has("restart")) and (($t.update.restart[0] | type) != "string" or ($t.update.restart[0] | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) update.restart must start with a bare executable name"
      elif ($t | has("update")) and ($t.update | has("restart")) and ([$t.update.restart[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:@~-]+$") | not))] | length) > 0 then "tool \($t.name) update.restart must be simple arguments without spaces"
      elif ($t | has("update")) and ($t.update | has("verify")) and (($t.update.verify | type) != "array" or ($t.update.verify | length) == 0) then "tool \($t.name) update.verify must be a non-empty array"
      elif ($t | has("update")) and ($t.update | has("verify")) and (($t.update.verify[0] | type) != "string" or ($t.update.verify[0] | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) update.verify must start with a bare executable name"
      elif ($t | has("update")) and ($t.update | has("verify")) and ([$t.update.verify[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:@~-]+$") | not))] | length) > 0 then "tool \($t.name) update.verify must be simple arguments without spaces"
      elif ($t | has("latest")) and (($t.latest | type) != "object") then "tool \($t.name) latest must be an object"
      elif ($t | has("latest")) and (($t.latest.run | type) != "array" or ($t.latest.run | length) == 0) then "tool \($t.name) latest.run must be a non-empty array"
      elif ($t | has("latest")) and (($t.latest.run[0] | type) != "string" or ($t.latest.run[0] | test("^[A-Za-z0-9._+-]+$") | not)) then "tool \($t.name) latest.run must start with a bare executable name"
      elif ($t | has("latest")) and ([$t.latest.run[] | select((type != "string") or (test("^[A-Za-z0-9._=+/:@~-]+$") | not))] | length) > 0 then "tool \($t.name) latest.run must be simple arguments without spaces"
      elif ($t | has("latest")) and (($t | has("command")) | not) then "tool \($t.name) latest needs command"
      elif ($t | has("git")) and (($t.git | type) != "object") then "tool \($t.name) git must be an object"
      elif ($t | has("git")) and (($t.git.repo | type) != "string" or ($t.git.repo | startswith("/") | not) or ($t.git.repo | test("[[:cntrl:]]"))) then "tool \($t.name) git.repo must be an absolute path on one line"
      elif ($t | has("git")) and ($t.git | has("remote")) and (($t.git.remote | type) != "string" or ($t.git.remote | test("^[A-Za-z0-9._-]+$") | not)) then "tool \($t.name) git.remote must be a simple remote name"
      elif ($t | has("git")) and ($t.git | has("branch")) and (($t.git.branch | type) != "string" or ($t.git.branch | test("^[A-Za-z0-9._/-]+$") | not)) then "tool \($t.name) git.branch must be a simple branch name"
      else empty
      end;
    def group_problem($g):
      if ($g | type) != "object" then "every entry in groups must be an object"
      elif ($g.name | type) != "string" or ($g.name | length) == 0 then "every group needs a non-empty name"
      elif ($g.name | test("^[A-Za-z0-9._+-]+$") | not) then "group name \($g.name) may use only letters, digits, dot, underscore, plus, and dash"
      elif ($g.tools | type) != "array" then "group \($g.name) tools must be an array"
      elif ($g.tools | length) == 0 then "group \($g.name) must list at least one tool"
      else empty
      end;
    def trigger_problem:
      if (.triggers | type) != "object" then ["triggers must be an object"]
      else
        [ (.triggers | keys[] | select(. != "daily" and . != "herdr-start")
            | "trigger \(.) is not a known trigger; use daily or herdr-start") ]
        + (if (.triggers | has("daily")) and ((.triggers.daily | type) != "object")
             then ["trigger daily must be an object"] else [] end)
        + (if (.triggers | has("daily")) and ((.triggers.daily | type) == "object") and (.triggers.daily | has("at"))
             and ((.triggers.daily.at | type) != "string" or (.triggers.daily.at | test("^([01][0-9]|2[0-3]):[0-5][0-9]$") | not))
             then ["trigger daily at must be a 24-hour HH:MM time"] else [] end)
        + (if (.triggers | has("herdr-start")) and ((.triggers["herdr-start"] | type) != "object")
             then ["trigger herdr-start must be an object"] else [] end)
        + (if (.triggers | has("herdr-start")) and ((.triggers["herdr-start"] | type) == "object") and (.triggers["herdr-start"] | has("socket"))
             and ((.triggers["herdr-start"].socket | type) != "string"
                  or (.triggers["herdr-start"].socket | startswith("/") | not)
                  or (.triggers["herdr-start"].socket | test("[[:cntrl:]]")))
             then ["trigger herdr-start socket must be an absolute path on one line"] else [] end)
      end;
    def all_tools: ((.tools // [])[], ((.groups // [])[] | select(type == "object") | .tools[]?));
    def problems:
      if type != "object" then ["the top level must be an object"]
      elif (has("tools") | not) and (has("groups") | not) then ["tools must be an array"]
      elif (has("tools")) and ((.tools | type) != "array") then ["tools must be an array"]
      elif (has("groups")) and ((.groups | type) != "array") then ["groups must be an array"]
      elif (has("groups")) and ((.groups | length) == 0) then ["groups must list at least one group"]
      else
        [(.groups // [])[] | group_problem(.)]
        + (if ([(.groups // [])[] | select(type == "object") | .name] | unique | length)
               != ([(.groups // [])[] | select(type == "object") | .name] | length)
             then ["group names must be unique"] else [] end)
        + [all_tools | tool_problem(.)]
        + (if ([all_tools] | length) == 0 then ["tools must list at least one tool"] else [] end)
        + (if ([all_tools | select(type == "object") | .name] | unique | length)
               != ([all_tools | select(type == "object") | .name] | length)
             then ["tool names must be unique"] else [] end)
        + (if has("triggers") then trigger_problem else [] end)
      end;
    problems | map(select(. != null)) | .[0] // "ok"
  ' "$config" 2>/dev/null)
  status=$?
  if [ "$status" -ne 0 ] || [ -z "$problem" ]; then
    CONFIG_PROBLEM='the watched tool registry is not valid JSON'
    return 1
  fi
  if [ "$problem" != ok ]; then
    CONFIG_PROBLEM=$problem
    return 1
  fi
  # shellcheck disable=SC2034 # Read by the scripts that source this library.
  CONFIG_PROBLEM=
  return 0
}

# fm_tool_registry_records <config-path>
#
# One record per tool. Top-level tools come first and keep the exact order and
# field meaning they had before groups existed, so a registry with no groups
# produces byte-identical records to the one this stream replaced.
fm_tool_registry_records() {
  jq -r '
    def record($t; $group):
      [ $t.name,
        ($t.command // ""),
        (($t.version_args // ["--version"]) | join(" ")),
        ($t.announce_pattern // ""),
        (($t.announce_args // $t.version_args // ["--version"]) | join(" ")),
        ($t.git.repo // ""),
        ($t.git.remote // "origin"),
        ($t.git.branch // ""),
        $group,
        (($t.update.run // []) | join(" ")),
        (($t.latest.run // []) | join(" ")),
        (($t.update.restart // []) | join(" ")),
        (($t.update.verify // []) | join(" "))
      ] | join("\u001f");
    ((.tools // [])[] | record(.; "")),
    ((.groups // [])[] | .name as $g | .tools[] | record(.; $g))
  ' "$1" 2>/dev/null
}

# fm_tool_registry_group_names <config-path>: declared group names, in config
# order. Read from the declarations rather than from the records, so the order an
# operator reads in the file is the order a listing prints.
fm_tool_registry_group_names() {
  jq -r '(.groups // [])[] | .name' "$1" 2>/dev/null
}

# fm_tool_registry_has_group <config-path> <name>
fm_tool_registry_has_group() {
  local config=$1 want=$2 name
  while IFS= read -r name; do
    [ "$name" = "$want" ] && return 0
  done < <(fm_tool_registry_group_names "$config")
  return 1
}

# fm_tool_registry_trigger <config-path> <trigger> <key> <default>: one trigger
# setting, or the default when the trigger or the key is absent.
fm_tool_registry_trigger() {
  local value
  value=$(jq -r --arg t "$2" --arg k "$3" '
    (.triggers // {})[$t] // null | if . == null then "" else (.[$k] // "") end
  ' "$1" 2>/dev/null)
  if [ -z "$value" ]; then
    printf '%s\n' "$4"
  else
    printf '%s\n' "$value"
  fi
}

# fm_tool_registry_trigger_enabled <config-path> <trigger>
fm_tool_registry_trigger_enabled() {
  local present
  present=$(jq -r --arg t "$2" 'if (.triggers // {}) | has($t) then "yes" else "no" end' "$1" 2>/dev/null)
  [ "$present" = yes ]
}
