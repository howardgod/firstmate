#!/usr/bin/env bash
# Run this home's verdict check on a local-only ship's ready branch: the
# local-only counterpart of the verdict gate bin/fm-pr-check.sh applies when it
# registers a PR. Only a task spawned with --require-verdict qualifies, and only
# once its done report has been accepted, which latches local_done_head= in its
# task metadata (bin/fm-dod-lib.sh). The check runs through fm_verdict_run
# (bin/fm-verdict-lib.sh) as
#   <command> <task worktree> no-pr <verdict folder> <base commit> <head commit>
# where <base commit> is the current tip of the branch bin/fm-merge-local.sh
# lands on and <head commit> is local_done_head; docs/configuration.md
# "Verdict check" owns that argument contract. A pass writes the line
# `<base commit> <head commit>` to state/<id>.verdict-passed, which
# bin/fm-crew-state.sh needs before it reads the done report as ready and
# bin/fm-merge-local.sh needs before it lands that head onto that base; once the
# base branch moves the pass no longer applies and the check must run again. A
# refusal records state/<id>.verdict-refused with the check's reason.
# Rerunning is safe: each run first discards the previous pass. Discarding and
# recording take the task's control lock, which bin/fm-merge-local.sh holds
# from reading the pass to landing, so a rerun never replaces a pass a landing
# is acting on; the command itself runs without it, because the watcher also
# waits on that lock, and a pass is recorded only if the head and base it
# checked are still current.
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
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "usage: fm-verdict-check.sh <task-id>" >&2
  exit 2
fi
ID=$1
META="$STATE/$ID.meta"
CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
take_control_lock() {
  fm_lock_acquire_wait "$CONTROL_LOCK" || { echo "error: cannot take the control lock for $ID at $CONTROL_LOCK" >&2; exit 1; }
  CONTROL_LOCK_HELD=1
}
drop_control_lock() {
  [ "$CONTROL_LOCK_HELD" = 0 ] || fm_lock_release "$CONTROL_LOCK" || true
  CONTROL_LOCK_HELD=0
}
trap drop_control_lock EXIT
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
take_control_lock
rm -f -- "$STATE/$ID.verdict-passed"
drop_control_lock
BASE=$(fm_dod_local_base_commit "$PROJ") \
  || fm_verdict_refuse "$STATE" "$ID" "$SUBJECT" "the base branch of $PROJ cannot be resolved for the verdict check" || exit 1
fm_verdict_run "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$STATE" "$ID" "$SUBJECT" \
  "$(fm_dod_meta_value "$META" worktree)" no-pr \
  "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$ID/verdicts" "$BASE" "$HEAD" || exit 1
take_control_lock
if [ "$(fm_dod_local_done_head "$META" 2>/dev/null)" != "$HEAD" ] \
  || [ "$(fm_dod_local_base_commit "$PROJ" 2>/dev/null)" != "$BASE" ]; then
  echo "error: $ID's ready head or base branch moved while its verdict check ran; run bin/fm-verdict-check.sh $ID again" >&2
  exit 1
fi
TMP=$(mktemp "$STATE/.verdict-passed.XXXXXX")
{ printf '%s %s\n' "$BASE" "$HEAD" > "$TMP" && mv -f -- "$TMP" "$STATE/$ID.verdict-passed"; } || { rm -f -- "$TMP"; exit 1; }
echo "verdict check passed $SUBJECT"
