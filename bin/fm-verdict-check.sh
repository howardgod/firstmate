#!/usr/bin/env bash
# Run this home's verdict check on a local-only ship's ready branch: the
# local-only counterpart of the verdict gate bin/fm-pr-check.sh applies when it
# registers a PR. Only a task spawned with --require-verdict qualifies, and only
# once its done report has been accepted, which latches local_done_head= in its
# task metadata (bin/fm-dod-lib.sh; bin/fm-rerecord-local-head.sh re-records it
# after a rebase). The check runs through fm_verdict_run
# (bin/fm-verdict-lib.sh) as
#   <command> <task worktree> no-pr <verdict folder> <base commit> <head commit>
# where <base commit> is the current tip of the branch bin/fm-merge-local.sh
# lands on and <head commit> is local_done_head; docs/configuration.md
# "Verdict check" owns that argument contract. A pass writes the line
# `<base commit> <head commit>` to state/<id>.verdict-passed, which
# bin/fm-crew-state.sh needs before it reads the done report as ready; once the
# base branch moves the pass no longer applies and the check must run again. A
# refusal records state/<id>.verdict-refused with the check's reason.
# Rerunning is safe: each run first discards the previous pass. The record is
# only the readiness signal: bin/fm-merge-local.sh never reads it and runs the
# check again itself before it lands the branch.
# Usage: fm-verdict-check.sh <task-id>
set -eu

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-verdict-lib.sh
. "$SCRIPT_DIR/fm-verdict-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "usage: fm-verdict-check.sh <task-id>" >&2
  exit 2
fi
ID=$1
META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || { echo "error: no task record for $ID at $META" >&2; exit 1; }
[ "$(fm_dod_meta_value "$META" kind)" = ship ] || { echo "error: $ID is not a ship task" >&2; exit 1; }
[ "$(fm_dod_meta_value "$META" require_verdict)" = 1 ] \
  || { echo "error: $ID was not spawned with --require-verdict, so it has no verdict to check" >&2; exit 1; }
MODE=$(fm_dod_meta_value "$META" mode)
[ "$MODE" = local-only ] \
  || { echo "error: $ID is mode=$MODE; a PR task's verdict is checked when bin/fm-pr-check.sh registers its PR" >&2; exit 1; }
HEAD=$(fm_dod_local_done_head "$META") || {
  echo "error: $ID has no accepted ready head yet; its done report is accepted when bin/fm-crew-state.sh reads it" >&2
  exit 1
}
BRANCH=$(fm_dod_meta_value "$META" branch)
SUBJECT="${BRANCH:-fm/$ID}@$HEAD"
PROJ=$(fm_dod_meta_value "$META" project)
rm -f -- "$STATE/$ID.verdict-passed"
BASE=$(fm_dod_local_base_commit "$PROJ" "$META") \
  || fm_verdict_refuse "$STATE" "$ID" "$SUBJECT" "the base branch of $PROJ cannot be resolved for the verdict check" || exit 1
fm_verdict_run "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$STATE" "$ID" "$SUBJECT" \
  "$(fm_dod_meta_value "$META" worktree)" no-pr \
  "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$ID/verdicts" "$BASE" "$HEAD" || exit 1
TMP=$(mktemp "$STATE/.verdict-passed.XXXXXX")
{ printf '%s %s\n' "$BASE" "$HEAD" > "$TMP" && mv -f -- "$TMP" "$STATE/$ID.verdict-passed"; } || { rm -f -- "$TMP"; exit 1; }
echo "verdict check passed $SUBJECT"
