#!/usr/bin/env bash
# fm-verdict-lib.sh - the single owner of running this home's verdict check for
# a ship spawned with --require-verdict, and of the folder and refusal record
# that run uses. docs/configuration.md "Verdict check" owns the operator-facing
# contract: the config file, the command's arguments, and what a refusal does.
# Sourced by bin/fm-pr-check.sh (a PR's ready report) and
# bin/fm-verdict-check.sh (a local-only ready branch), after
# bin/fm-timeout-lib.sh, and by bin/fm-spawn.sh and bin/fm-control.sh for the
# brief's verdict folder.
#
# <state>/<id>.verdict-refused holds url=<subject> and reason=<line> of the last
# refusal; fm_dod_verdict_pending in bin/fm-dod-lib.sh reads it, and a pass
# removes it.

# fm_verdict_dir <meta> <data-dir> <id>
# Prints the task's verdict folder: its recorded verdict_dir=, or
# <data-dir>/<id>/verdicts for a task recorded before verdict_dir existed.
fm_verdict_dir() {
  local dir
  dir=$(grep '^verdict_dir=' "$1" 2>/dev/null | tail -1 | cut -d= -f2-)
  printf '%s\n' "${dir:-$2/$3/verdicts}"
}

# fm_verdict_brief_dirs <brief>
# Prints each folder the brief's verdict section names: the `Verdict folder:`
# line bin/fm-brief.sh --require-verdict writes directly under the
# `# Independent verdict` heading and its `Verdict requirement: required`
# line, so a line of the same shape quoted elsewhere in the brief is not read.
# Returns 1 when the brief names none.
fm_verdict_brief_dirs() {
  awk '
    prev2 == "# Independent verdict" && prev1 == "Verdict requirement: required" && sub(/^Verdict folder: /, "") { print; n++ }
    { prev2 = prev1; prev1 = $0 }
    END { exit !n }
  ' "$1"
}

# fm_verdict_relaunch_brief_check <brief> <verdict-dir> <id>
# A relaunch keeps the folder its task recorded at spawn. Returns 1, with the
# refusal on stderr, when <brief>'s verdict section names another folder; a
# brief naming none (scaffolded before the folder line existed) passes.
fm_verdict_relaunch_brief_check() {
  local named
  named=$(fm_verdict_brief_dirs "$1") || return 0
  [ "$named" != "$2" ] || return 0
  echo "error: verdict folder mismatch for $3: the brief's verdict section names $(printf '%s\n' "$named" | paste -sd ' ' -) but this spawn's verdict check reads $2 (the folder recorded when $3 was spawned); restore the brief's Verdict folder line to $2" >&2
  return 1
}

# fm_verdict_refuse <state> <id> <subject> <reason>
# Records the refusal and prints `error: verdict check refused <subject>:
# <reason>` on stderr. Always returns 1.
fm_verdict_refuse() {
  local tmp
  if tmp=$(mktemp "$1/.verdict-refused.XXXXXX"); then
    { printf 'url=%s\nreason=%s\n' "$3" "$4" > "$tmp" && mv -f -- "$tmp" "$1/$2.verdict-refused"; } || rm -f -- "$tmp"
  fi
  echo "error: verdict check refused $3: $4" >&2
  return 1
}

# fm_verdict_run <config-dir> <state> <id> <subject> <worktree> <arg>...
# Runs the first line of <config-dir>/verdict-check, split on whitespace, as
# `<command words> <worktree> <arg>...` under a 120-second bound. Exit 0
# removes the refusal record and returns 0. An absent or blank config, a
# missing worktree, any other exit, or a timeout refuses through
# fm_verdict_refuse, with the first non-blank stderr line as the reason.
fm_verdict_run() {
  local config=$1/verdict-check state=$2 id=$3 subject=$4 wt=$5 rc=0 err reason
  local -a cmd=()
  shift 5
  [ ! -f "$config" ] || read -r -a cmd < "$config" || true
  [ "${#cmd[@]}" -gt 0 ] \
    || fm_verdict_refuse "$state" "$id" "$subject" "this task requires a verdict but $config names no check command" || return 1
  [ -n "$wt" ] && [ -d "$wt" ] \
    || fm_verdict_refuse "$state" "$id" "$subject" "the task worktree is unavailable to the verdict check" || return 1
  err=$(fm_run_timed 120 "${cmd[@]}" "$wt" "$@" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" != 0 ]; then
    reason=$(printf '%s\n' "$err" | sed '/^[[:space:]]*$/d' | head -1)
    if fm_timed_out "$rc"; then
      reason="the check command timed out after 120s"
    fi
    fm_verdict_refuse "$state" "$id" "$subject" "${reason:-the check command exited $rc with no reason}"
    return 1
  fi
  rm -f -- "$state/$id.verdict-refused"
}
