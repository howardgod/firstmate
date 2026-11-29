#!/usr/bin/env bash
# fm-launch-preset-lib.sh - the single owner of the opt-in per-spawn launch
# preset for Claude Code workers: the preset file, its schema, every refusal,
# which preset arguments firstmate's own flags replace, and how a preset's
# arguments, environment, and settings are rendered into the launch.
#
# docs/configuration.md "Launch presets (config/launch-presets)" owns the
# operator-facing contract. Sourced by bin/fm-spawn.sh and bin/fm-control.sh,
# after bin/fm-claude-gateway-lib.sh and bin/fm-worker-account-lib.sh, whose
# environment lists the reserved-name check below reads.
#
# A preset is config/launch-presets/<name>.json in the launching home, chosen
# for one ship or scout with `fm-spawn.sh --launch-preset <name>`. It is a JSON
# object with these optional keys and no others:
#   args              array of strings: extra `claude` arguments, each one
#                     literal word, placed right after `claude` and before
#                     every flag firstmate passes
#   env               object of NAME -> string: literal environment for the
#                     `claude` process only
#   path_prepend      array of absolute directories put in front of the pane's
#                     own PATH for the `claude` process only
#   settings_command  array of strings: an argv run without a shell at every
#                     launch; its stdout must be one JSON object of Claude Code
#                     settings. The first word is an absolute path to an
#                     executable file, or a bare name found on PATH
# No value is ever evaluated as shell text. Every string must be free of
# control characters, because the launch is one command line.
#
# Firstmate's launch wins over the preset:
#   - Settings: Claude Code takes one --settings value, so firstmate merges the
#     settings_command output beneath its own worker settings (and beneath the
#     gateway settings on a gateway launch) and passes the one merged value. A
#     key both name keeps firstmate's value.
#   - Replaced flags: an `args` entry naming a flag firstmate passes itself is
#     left out of the launch and named on stderr. --permission-mode,
#     --dangerously-skip-permissions, and --allow-dangerously-skip-permissions
#     are always firstmate's (config/claude-permission-mode); --model and
#     --effort are firstmate's only when the launch passes them, so a preset
#     may carry a default model that an explicit `--model` replaces.
#   - Refused flags: --settings and --append-system-prompt are refused in
#     `args`, because firstmate always passes each and Claude Code keeps only
#     one, so a preset copy would be lost silently. Use settings_command and
#     --append-system-prompt-file, which combine with firstmate's values.
#   - Environment: a name firstmate sets or clears on a Claude launch is
#     refused (fm_launch_preset_env_reserved below): FM_*, GIT_CONFIG_*, PATH
#     (use path_prepend), and the listed names.
# `args` come before firstmate's flags so an option with an optional value,
# such as --remote-control, can never swallow the launch prompt.
#
# Refusals (all before any endpoint, worktree, or record exists, and before a
# relaunch stops the running agent): a harness other than claude, a raw launch
# command, a --secondmate spawn, backend t3code (T3 starts the agent itself),
# a malformed name, a missing or unreadable file, a schema violation, a
# refused flag or reserved environment name, jq absent, and a settings_command
# that cannot run, exits nonzero, or prints anything but one JSON object.

# Environment names a preset may not set, beyond the FM_* and GIT_CONFIG_*
# patterns and the gateway and account lists the check appends.
FM_LAUNCH_PRESET_ENV_RESERVED="PATH CLAUDE_CONFIG_DIR CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION CLAUDE_CODE_SEND_FEEDBACK TRACEPARENT GOTMPDIR COMPACT_ADVISER_DISABLE DISABLE_AUTOUPDATER LAVISH_AXI_HOST"

fm_launch_preset_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

# fm_launch_preset_file <config-dir> <name>
fm_launch_preset_file() {
  printf '%s\n' "$1/launch-presets/$2.json"
}

# fm_launch_preset_env_reserved <name>
# Returns 0 when firstmate sets or clears <name> on a Claude launch.
fm_launch_preset_env_reserved() {
  local name=$1 reserved
  case "$name" in FM_* | GIT_CONFIG_*) return 0 ;; esac
  for reserved in $FM_LAUNCH_PRESET_ENV_RESERVED ${FM_CLAUDE_GATEWAY_SCRUB:-} \
    ${FM_CLAUDE_GATEWAY_CREDENTIAL_SCRUB:-} ${FM_CLAUDE_GATEWAY_MODEL_ROLES:-} \
    ${FM_WORKER_ACCOUNT_CLAUDE_SHED:-}; do
    [ "$name" != "$reserved" ] || return 0
  done
  return 1
}

# fm_launch_preset_arg_flag <arg>
# Prints the flag name of one `args` word: the word itself, or the part before
# `=` for a --flag=value word.
fm_launch_preset_arg_flag() {
  case "$1" in
  --*=*) printf '%s\n' "${1%%=*}" ;;
  *) printf '%s\n' "$1" ;;
  esac
}

# fm_launch_preset_check <config-dir> <name> <harness> <kind> <raw-launch 0|1> <backend>
# Every refusal except the settings_command run. Returns 0 when the preset may
# be used for this launch; otherwise prints one error line and returns 1.
fm_launch_preset_check() {
  local config=$1 name=$2 harness=$3 kind=$4 raw=$5 backend=$6
  local file problem arg flag env_name known
  if [ "$kind" = secondmate ]; then
    echo "error: --launch-preset applies to ships and scouts; a secondmate launches on its own configured profile" >&2
    return 1
  fi
  if [ "$raw" = 1 ]; then
    echo "error: --launch-preset cannot be applied to a raw launch command, which runs verbatim; pass --harness claude" >&2
    return 1
  fi
  if [ "$harness" != claude ]; then
    echo "error: --launch-preset $name applies to the claude harness only (got $harness); a preset adds Claude Code arguments, environment, and settings" >&2
    return 1
  fi
  if [ "$backend" = t3code ]; then
    echo "error: --launch-preset cannot be applied on backend=t3code because T3 starts the agent itself; choose another backend" >&2
    return 1
  fi
  case "$name" in
  '' | [!A-Za-z0-9]* | *[!A-Za-z0-9._-]*)
    echo "error: --launch-preset name '$name' must start with a letter or digit and hold only letters, digits, '.', '_' and '-'" >&2
    return 1
    ;;
  esac
  [ "${#name}" -le 64 ] || {
    echo "error: --launch-preset name is longer than 64 characters" >&2
    return 1
  }
  file=$(fm_launch_preset_file "$config" "$name")
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    known=$(cd "$config/launch-presets" 2>/dev/null && for arg in *.json; do [ -f "$arg" ] && printf '%s ' "${arg%.json}"; done)
    echo "error: unknown launch preset '$name': $file is not a readable file (this home's presets: ${known:-none})" >&2
    return 1
  fi
  command -v jq >/dev/null 2>&1 || {
    echo "error: --launch-preset needs jq to read $file" >&2
    return 1
  }
  problem=$(jq -r '
    def ctl: explode | any(.[]; . < 32 or . == 127);
    def strings_ok: type == "array" and all(.[]; type == "string" and (ctl | not));
    if type != "object" then "must hold one JSON object"
    elif (keys - ["args", "env", "path_prepend", "settings_command"] | length) > 0 then
      "has unknown key(s): " + (keys - ["args", "env", "path_prepend", "settings_command"] | join(", "))
    elif has("args") and (.args | strings_ok | not) then
      "args must be an array of strings without control characters"
    elif has("env") and ((.env | type) != "object" or (.env | to_entries
        | all(.[]; (.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) and (.value | type) == "string" and (.value | ctl | not)) | not)) then
      "env must map environment names to strings without control characters"
    elif has("path_prepend") and ((.path_prepend | strings_ok | not)
        or (.path_prepend | all(.[]; startswith("/") and (contains(":") | not)) | not)) then
      "path_prepend must be an array of absolute directories without a colon"
    elif has("settings_command") and ((.settings_command | strings_ok | not) or (.settings_command | length) == 0) then
      "settings_command must be a non-empty array of strings without control characters"
    else empty end' "$file" 2>/dev/null) || problem='is not valid JSON'
  if [ -n "$problem" ]; then
    echo "error: launch preset $file $problem" >&2
    return 1
  fi
  while IFS= read -r arg; do
    flag=$(fm_launch_preset_arg_flag "$arg")
    case "$flag" in
    --settings)
      echo "error: launch preset $file carries --settings in args, but Claude Code takes one --settings value and firstmate passes it; name the preset's settings in settings_command so they are merged" >&2
      return 1
      ;;
    --append-system-prompt)
      echo "error: launch preset $file carries --append-system-prompt in args, but firstmate passes that flag and Claude Code keeps only one; use --append-system-prompt-file, which combines with it" >&2
      return 1
      ;;
    esac
  done < <(jq -r '.args // [] | .[]' "$file")
  while IFS= read -r env_name; do
    if fm_launch_preset_env_reserved "$env_name"; then
      if [ "$env_name" = PATH ]; then
        echo "error: launch preset $file sets PATH in env; list directories in path_prepend so the pane's own PATH is kept" >&2
      else
        echo "error: launch preset $file sets $env_name in env, a name firstmate sets or clears on every Claude launch" >&2
      fi
      return 1
    fi
  done < <(jq -r '.env // {} | keys[]' "$file")
  return 0
}

# fm_launch_preset_args <config-dir> <name> [<flag>...]
# Prints the checked preset's `args` as shell-quoted words, each followed by a
# space. The permission flags, and every <flag> the caller names because this
# launch passes it (--model, --effort), are left out with their value and
# named on stderr. An empty <flag> names nothing.
fm_launch_preset_args() {
  local config=$1 name=$2 file arg flag owned skip=0 dropped
  shift 2
  file=$(fm_launch_preset_file "$config" "$name")
  while IFS= read -r arg; do
    if [ "$skip" = 1 ]; then
      skip=0
      continue
    fi
    flag=$(fm_launch_preset_arg_flag "$arg")
    dropped=0
    case "$flag" in
    --dangerously-skip-permissions | --allow-dangerously-skip-permissions) dropped=1 ;;
    --permission-mode)
      dropped=1
      [ "$arg" != "$flag" ] || skip=1
      ;;
    *)
      for owned in "$@"; do
        [ -n "$owned" ] && [ "$flag" = "$owned" ] || continue
        dropped=1
        [ "$arg" != "$flag" ] || skip=1
      done
      ;;
    esac
    if [ "$dropped" = 1 ]; then
      echo "note: launch preset $name: left out its $flag because firstmate passes its own on this launch" >&2
      continue
    fi
    fm_launch_preset_quote "$arg"
    printf ' '
  done < <(jq -r '.args // [] | .[]' "$file")
}

# fm_launch_preset_env <config-dir> <name>
# Prints the checked preset's environment as shell assignments, each followed
# by a space, for the front of the `claude` command: PATH first, with the
# pane's own PATH expanded there, then each `env` entry.
fm_launch_preset_env() {
  local config=$1 name=$2 file dirs env_name
  file=$(fm_launch_preset_file "$config" "$name")
  dirs=$(jq -r '.path_prepend // [] | join(":")' "$file")
  if [ -n "$dirs" ]; then
    # shellcheck disable=SC2016  # $PATH expands in the worker pane, not here
    printf 'PATH=%s:"$PATH" ' "$(fm_launch_preset_quote "$dirs")"
  fi
  while IFS= read -r env_name; do
    printf '%s=%s ' "$env_name" "$(fm_launch_preset_quote "$(jq -r --arg k "$env_name" '.env[$k]' "$file")")"
  done < <(jq -r '.env // {} | keys_unsorted[]' "$file")
}

# fm_launch_preset_settings <config-dir> <name> <firstmate-settings-json>
# Runs the checked preset's settings_command and prints its output merged
# beneath <firstmate-settings-json>, as one compact JSON object. Prints
# nothing when the preset names no settings_command. On failure prints one
# error line and returns 1.
fm_launch_preset_settings() {
  local config=$1 name=$2 base=$3 file word out merged
  local -a cmd=()
  file=$(fm_launch_preset_file "$config" "$name")
  while IFS= read -r word; do
    cmd+=("$word")
  done < <(jq -r '.settings_command // [] | .[]' "$file")
  [ "${#cmd[@]}" -gt 0 ] || return 0
  case "${cmd[0]}" in
  /*) ;;
  */*)
    echo "error: launch preset $file settings_command must start with an absolute path or a bare command name (got '${cmd[0]}')" >&2
    return 1
    ;;
  *)
    word=$(type -P -- "${cmd[0]}" 2>/dev/null) || {
      echo "error: launch preset $file settings_command '${cmd[0]}' was not found on PATH" >&2
      return 1
    }
    cmd[0]=$word
    ;;
  esac
  if [ ! -f "${cmd[0]}" ] || [ ! -x "${cmd[0]}" ]; then
    echo "error: launch preset $file settings_command '${cmd[0]}' is not an executable file" >&2
    return 1
  fi
  out=$("${cmd[@]}" </dev/null) || {
    echo "error: launch preset $file settings_command failed (${cmd[*]})" >&2
    return 1
  }
  merged=$(printf '%s' "$out" | jq -c -s --argjson fm "$base" 'if length == 1 and (.[0] | type) == "object" then .[0] * $fm else error("not one object") end' 2>/dev/null) || {
    echo "error: launch preset $file settings_command did not print one JSON object (${cmd[*]})" >&2
    return 1
  }
  printf '%s\n' "$merged"
}
