#!/usr/bin/env bash
# fm-launch-preset-lib.sh - the single owner of the opt-in per-spawn launch
# preset for Claude Code workers: reading config/launch-presets/<name>.json,
# every refusal, which preset arguments firstmate's own flags replace, how
# a preset's arguments, environment, and settings are rendered into the launch,
# and reading a project's default preset from config/project-launch-preset.
#
# docs/configuration.md "Launch presets (config/launch-presets)" owns the
# operator-facing contract: the file schema, the rules by which firstmate's
# launch wins, and what is refused. Sourced by bin/fm-spawn.sh and
# bin/fm-control.sh, after bin/fm-claude-gateway-lib.sh and
# bin/fm-worker-account-lib.sh, whose environment lists the reserved-name
# check below reads.
#
# Mechanics this library adds to that contract:
#   - No preset value is ever evaluated as shell text. Arguments and
#     environment values are single-quoted into the launch line, and
#     settings_command is an argv run directly, never through a shell; a bare
#     first word is resolved with `type -P`, so it can only name a file on
#     PATH, never a shell builtin or function.
#   - `args` are rendered before every flag firstmate passes, so an option
#     with an optional value, such as --remote-control, is always followed by
#     a flag and can never swallow the launch prompt.
#   - The environment is rendered as assignments in front of the `claude`
#     command, so it reaches that process only and nothing is exported into
#     the pane shell. Firstmate's own `env -u` and assignments follow it, and
#     the names it sets earlier on the line are refused outright
#     (fm_launch_preset_env_reserved).
#   - The settings_command output is merged with jq's recursive `*`, the
#     firstmate settings on the right, so a key both name keeps firstmate's
#     value.
#   - claude_config_dir is the Claude config directory the worker reads. It is
#     not an environment entry: bin/fm-spawn.sh exports it before it registers
#     workspace trust, so bin/fm-claude-trust.sh writes the store the worker
#     will read, and forwards it onto the launch as it forwards its own.
#   - A path_prepend directory holding an executable `claude` is a wrapper
#     that can set its own CLAUDE_CONFIG_DIR, which firstmate cannot see, so
#     such a preset must declare claude_config_dir.
#   - verdict_dir is the per-task folder a ship's verdict check reads
#     (fm_launch_preset_verdict_dir resolves it). Declaring it makes
#     --require-verdict mandatory for a fresh ship on the preset; bin/fm-spawn.sh
#     enforces that, not fm_launch_preset_check, so a relaunch of a task spawned
#     before the key was added still runs on its recorded folder.
#   - Every check runs before any endpoint, worktree, or record exists, and
#     bin/fm-control.sh runs the same checks before a relaunch stops the
#     running agent.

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

# fm_launch_preset_readable <config-dir> <name>
# Returns 0 when <name> is a valid preset name whose file is readable and jq is
# installed to read it; otherwise prints one error line and returns 1.
fm_launch_preset_readable() {
  local config=$1 name=$2 file known arg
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
}

# fm_launch_preset_verdict_dir <config-dir> <name> <task-id>
# Prints the absolute verdict folder the readable preset <name> declares for
# <task-id>: its verdict_dir template with a leading `~/` read as $HOME/ and
# every `{task}` replaced by <task-id>, with nothing evaluated as shell text.
# Prints nothing when the preset declares no verdict_dir. A verdict_dir that is
# not a string starting with `/` or `~/`, holding `{task}`, and free of control
# characters and `..` segments prints one error line and returns 1.
fm_launch_preset_verdict_dir() {
  local config=$1 name=$2 id=$3 file template
  file=$(fm_launch_preset_file "$config" "$name")
  # A declared value prints with a leading "v", so an empty string still reads
  # as declared and is refused below rather than as no verdict_dir at all.
  template=$(jq -r 'if has("verdict_dir") then
      if (.verdict_dir | type) == "string" and (.verdict_dir | explode | any(.[]; . < 32 or . == 127) | not)
      then "v" + .verdict_dir else "v\u0001" end
    else empty end' "$file" 2>/dev/null) || {
    echo "error: launch preset $file is not valid JSON" >&2
    return 1
  }
  [ -n "$template" ] || return 0
  template=${template#v}
  case "$template" in
  /*'{task}'* | \~/*'{task}'*) ;;
  *)
    echo "error: launch preset $file verdict_dir must be a string that starts with '/' or '~/' and holds {task}, such as \"~/evidence/{task}/verdicts\"" >&2
    return 1
    ;;
  esac
  case "/$template/" in
  */../* | */./*)
    echo "error: launch preset $file verdict_dir must not hold a '.' or '..' path segment" >&2
    return 1
    ;;
  esac
  case "$template" in \~/*) template="$HOME/${template#\~/}" ;; esac
  printf '%s\n' "${template//\{task\}/$id}"
}

# fm_launch_preset_check <config-dir> <name> <harness> <kind> <raw-launch 0|1> <backend>
# Every refusal except the settings_command run. Returns 0 when the preset may
# be used for this launch; otherwise prints one error line and returns 1.
fm_launch_preset_check() {
  local config=$1 name=$2 harness=$3 kind=$4 raw=$5 backend=$6
  local file problem arg flag env_name config_dir dir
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
  fm_launch_preset_readable "$config" "$name" || return 1
  file=$(fm_launch_preset_file "$config" "$name")
  problem=$(jq -r '
    def ctl: explode | any(.[]; . < 32 or . == 127);
    def strings_ok: type == "array" and all(.[]; type == "string" and (ctl | not));
    if type != "object" then "must hold one JSON object"
    elif (keys - ["args", "env", "path_prepend", "settings_command", "claude_config_dir", "verdict_dir"] | length) > 0 then
      "has unknown key(s): " + (keys - ["args", "env", "path_prepend", "settings_command", "claude_config_dir", "verdict_dir"] | join(", "))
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
    elif has("claude_config_dir") and ((.claude_config_dir | type) != "string"
        or (.claude_config_dir | startswith("/") | not) or (.claude_config_dir | ctl)) then
      "claude_config_dir must be an absolute directory path without control characters"
    else empty end' "$file" 2>/dev/null) || problem='is not valid JSON'
  if [ -n "$problem" ]; then
    echo "error: launch preset $file $problem" >&2
    return 1
  fi
  fm_launch_preset_verdict_dir "$config" "$name" check >/dev/null || return 1
  config_dir=$(jq -r '.claude_config_dir // empty' "$file")
  if [ -n "$config_dir" ] && [ ! -d "$config_dir" ]; then
    echo "error: launch preset $file claude_config_dir $config_dir is not an existing directory" >&2
    return 1
  fi
  if [ -z "$config_dir" ]; then
    while IFS= read -r dir; do
      [ -f "$dir/claude" ] && [ -x "$dir/claude" ] || continue
      echo "error: launch preset $file puts $dir/claude in front of the worker's claude but declares no claude_config_dir; that claude can read a Claude config directory other than the store where firstmate registers workspace trust, and the worker would stop on a trust dialog firstmate cannot answer; set claude_config_dir to the directory it uses" >&2
      return 1
    done < <(jq -r '.path_prepend // [] | .[]' "$file")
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

# fm_launch_preset_config_dir <config-dir> <name> <worker-account>
# Prints the checked preset's claude_config_dir, or nothing when it declares
# none. <worker-account> is this launch's fm_worker_account_select output: a
# pinned or chosen account also names the config directory, so a preset that
# declares one too prints one error line and returns 1 instead of picking.
fm_launch_preset_config_dir() {
  local config=$1 name=$2 account=$3 file dir
  file=$(fm_launch_preset_file "$config" "$name")
  dir=$(jq -r '.claude_config_dir // empty' "$file")
  [ -n "$dir" ] || return 0
  if [ -n "$account" ]; then
    echo "error: launch preset $name declares claude_config_dir $dir, but this launch's Claude worker account (${account%%$'\t'*}, from config/claude-account or config/claude-accounts) also selects one; a launch reads one config directory, so use one or the other" >&2
    return 1
  fi
  printf '%s\n' "$dir"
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

# fm_launch_preset_project_default <config-dir> <project-name>
# Prints the launch preset config/project-launch-preset declares as
# <project-name>'s default, or nothing when the file is absent or names no
# default for that project. One `<project-name> <preset-name>` line per
# project: the preset is the last whitespace-separated field, so the name
# before it may contain spaces; blank lines and lines whose first non-blank
# character is `#` are ignored. A line without both fields, a project named
# twice, or an unreadable file prints one error line and returns 1, because a
# misread default would let a ship launch without the gates its preset carries.
fm_launch_preset_project_default() {
  local config=$1 project=$2 file line name preset found='' seen=$'\n'
  file="$config/project-launch-preset"
  [ -e "$file" ] || [ -L "$file" ] || return 0
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "error: $file is not a readable file, so no project's default launch preset can be read; fix or remove it" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in '' | '#'*) continue ;; esac
    preset=${line##*[[:space:]]}
    name=${line%"$preset"}
    name=${name%"${name##*[![:space:]]}"}
    if [ -z "$name" ]; then
      echo "error: $file line '$line' needs <project-name> <preset-name>" >&2
      return 1
    fi
    case "$seen" in
    *$'\n'"$name"$'\n'*)
      echo "error: $file names project '$name' twice" >&2
      return 1
      ;;
    esac
    seen="$seen$name"$'\n'
    [ "$name" != "$project" ] || found=$preset
  done <"$file"
  [ -z "$found" ] || printf '%s\n' "$found"
}

# fm_launch_preset_relaunch_drop_check <config-dir> <project-dir> <kind> <mode> <preset> <target-harness>
# A relaunch onto another harness drops the task's recorded <preset>. For a
# ship of a project that declares a default preset, that is refused unless the
# ship's mode is no-mistakes: such a ship runs either a launch preset or the
# no-mistakes pipeline, never neither. Returns 0 when the drop is allowed;
# otherwise prints one error line and returns 1.
fm_launch_preset_relaunch_drop_check() {
  local config=$1 project=$2 kind=$3 mode=$4 preset=$5 harness=$6 default
  [ "$kind" = ship ] && [ -n "$preset" ] && [ "$mode" != no-mistakes ] || return 0
  default=$(fm_launch_preset_project_default "$config" "$(basename "$project")") || return 1
  [ -n "$default" ] || return 0
  echo "error: relaunching onto $harness would drop launch preset $preset from this $mode ship, but project $(basename "$project") declares default launch preset $default in config/project-launch-preset, so its ships run either a launch preset or the no-mistakes pipeline; relaunch on claude instead" >&2
  return 1
}
