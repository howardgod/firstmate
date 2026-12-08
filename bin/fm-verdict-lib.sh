#!/usr/bin/env bash
# fm-verdict-lib.sh - the single owner of running this home's verdict check for
# a ship spawned with --require-verdict, and of the refusal record that run
# uses. docs/configuration.md "Verdict check" owns the operator-facing
# contract: the config file, the verdict folder, the command's arguments, and
# what a refusal does. Sourced by bin/fm-pr-check.sh (a PR's ready report),
# bin/fm-verdict-check.sh (a local-only ready branch), and
# bin/fm-merge-local.sh (that branch's landing), after bin/fm-timeout-lib.sh.
#
# <state>/<id>.verdict-refused holds url=<subject> and reason=<line> of the last
# refusal; fm_dod_verdict_pending in bin/fm-dod-lib.sh reads it, and a pass
# removes it.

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
# `<command words> <worktree> <arg>...` under a 120-second bound. The second
# <arg> is always the verdict folder, which must be absolute: the check may
# run from the task worktree, where a relative folder names a path the worker
# controls. Exit 0
# removes the refusal record and returns 0. An absent or blank config, a
# missing worktree, a relative verdict folder, any other exit, or a timeout
# refuses through fm_verdict_refuse, with the first non-blank stderr line as
# the reason.
fm_verdict_run() {
  local config=$1/verdict-check state=$2 id=$3 subject=$4 wt=$5 rc=0 err reason
  local -a cmd=()
  shift 5
  [ ! -f "$config" ] || read -r -a cmd < "$config" || true
  [ "${#cmd[@]}" -gt 0 ] \
    || fm_verdict_refuse "$state" "$id" "$subject" "this task requires a verdict but $config names no check command" || return 1
  [ -n "$wt" ] && [ -d "$wt" ] \
    || fm_verdict_refuse "$state" "$id" "$subject" "the task worktree is unavailable to the verdict check" || return 1
  case "${2:-}" in /*) ;; *) fm_verdict_refuse "$state" "$id" "$subject" \
    "the verdict folder '${2:-}' is not absolute; set FM_DATA_OVERRIDE (or FM_HOME) to an absolute path" || return 1 ;; esac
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
