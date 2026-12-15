#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Terminate a running AWS Batch job (an array job ends all of its children).
# Nothing is terminated unless you pass --yes.
#
# Usage: scripts/cancel_job.sh JOB_ID_OR_NAME [-r REASON] [-q QUEUE] [--yes]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
    cat <<'USAGE'
Terminate a FLUKA job on AWS Batch.

Usage: scripts/cancel_job.sh JOB_ID_OR_NAME [options]

  JOB_ID_OR_NAME  a Batch job id (UUID), or the JOBNAME used at submit time
  -r REASON       reason recorded by AWS Batch (default: "cancelled by user")
  -q QUEUE        queue to search when a JOBNAME is given (default: both queues of the stack)
  --yes           really terminate; without it the script only shows what it would do
  --dry-run       same as leaving --yes out
  -h, --help      show this help

Examples:
  scripts/cancel_job.sh water1
  scripts/cancel_job.sh 12345678-1234-1234-1234-123456789abc --yes
USAGE
}

TARGET=""
REASON="cancelled by user"
QUEUES=""
CONFIRM=false

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --yes) CONFIRM=true; shift ;;
        --dry-run) CONFIRM=false; shift ;;
        -r) [ -n "${2:-}" ] || die "-r needs a reason"; REASON="$2"; shift 2 ;;
        -q) [ -n "${2:-}" ] || die "-q needs a queue name"; QUEUES="$2"; shift 2 ;;
        -*) usage >&2; die "unknown option: $1" ;;
        *)
            [ -z "$TARGET" ] || die "only one JOB_ID_OR_NAME is accepted"
            TARGET="$1"; shift ;;
    esac
done

[ -n "$TARGET" ] || { usage >&2; die "JOB_ID_OR_NAME is required"; }
[[ "$REASON" =~ ^[A-Za-z0-9\ ._,:-]{1,200}$ ]] || die "the reason may only contain letters, digits, spaces and . _ , : -"

load_config
load_state
QUEUES="${QUEUES:-${FLUKA_SPOT_QUEUE:-}}"

UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
JOB_ID=""

if [[ "$TARGET" =~ $UUID_RE ]]; then
    JOB_ID="$TARGET"
else
    valid_name "$TARGET" || die "invalid JOBNAME '${TARGET}'"
    [ -n "${QUEUES// /}" ] || die "no queue known: use -q, or run scripts/deploy.sh first"
    MATCHES=""
    for q in $QUEUES; do
        for status in RUNNING RUNNABLE STARTING SUBMITTED PENDING; do
            ids="$(aws batch list-jobs --job-queue "$q" --job-status "$status" \
                --query "jobSummaryList[?jobName=='${TARGET}-simulate'].jobId" --output text)"
            [ -z "$ids" ] || MATCHES="${MATCHES} ${ids}"
        done
    done
    # shellcheck disable=SC2086
    set -- $MATCHES
    [ $# -gt 0 ] || die "no active job named '${TARGET}-simulate' in: ${QUEUES}"
    if [ $# -gt 1 ]; then
        printf '[ERROR] %s active jobs match; pass one Job ID instead:\n' "$#" >&2
        printf '  %s\n' "$@" >&2
        exit 1
    fi
    JOB_ID="$1"
fi

DETAILS="$(aws batch describe-jobs --jobs "$JOB_ID" \
    --query 'jobs[0].[jobName,status,arrayProperties.size]' --output text)"
[ -n "$DETAILS" ] && [ "$DETAILS" != "None" ] || die "job not found: ${JOB_ID}"
echo "======================================================"
echo "  Job id      : ${JOB_ID}"
echo "  Name/status : ${DETAILS}  (name, status, array size)"
echo "======================================================"

if [ "$CONFIRM" != true ]; then
    info "Not terminated. Run again with --yes to terminate this job."
    exit 0
fi

aws batch terminate-job --job-id "$JOB_ID" --reason "$REASON"
info "Termination requested. Children that already finished keep their results."
