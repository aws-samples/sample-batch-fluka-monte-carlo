#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Download the result files of one job from S3 with "aws s3 sync" (safe to re-run).
#
# Usage: scripts/download_results.sh JOBNAME [-o DIR] [-b BUCKET] [--dry-run]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
    cat <<'USAGE'
Download the results of a FLUKA job from S3.

Usage: scripts/download_results.sh JOBNAME [options]

  JOBNAME        job name used at submit time (letters, digits, _ and -)
  -o OUTPUT_DIR  local directory (default: ./results/JOBNAME)
  -b BUCKET      S3 bucket (default: the one from .state/stack.env)
  --dry-run      list the files and sizes, download nothing
  -h, --help     show this help

Example:
  scripts/download_results.sh water1 -o ./water1_results
USAGE
}

JOBNAME=""
OUTPUT_DIR=""
BUCKET=""
DRY_RUN=false

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -o) [ -n "${2:-}" ] || die "-o needs a directory"; OUTPUT_DIR="$2"; shift 2 ;;
        -b) [ -n "${2:-}" ] || die "-b needs a bucket name"; BUCKET="$2"; shift 2 ;;
        -*) usage >&2; die "unknown option: $1" ;;
        *)
            [ -z "$JOBNAME" ] || die "only one JOBNAME is accepted"
            JOBNAME="$1"; shift ;;
    esac
done

[ -n "$JOBNAME" ] || { usage >&2; die "JOBNAME is required"; }
valid_name "$JOBNAME" || die "invalid JOBNAME '${JOBNAME}': use letters, digits, _ and - (1-128 characters)"

load_config
load_state
BUCKET="${BUCKET:-${FLUKA_S3_BUCKET:-}}"
[ -n "$BUCKET" ] || die "no S3 bucket: use -b, or run scripts/deploy.sh first"
valid_bucket "$BUCKET" || die "invalid bucket name: ${BUCKET}"
OUTPUT_DIR="${OUTPUT_DIR:-./results/${JOBNAME}}"

S3_RESULT_PATH="s3://${BUCKET}/fluka/results/${JOBNAME}/"

LISTING="$(aws s3 ls "$S3_RESULT_PATH" --recursive || true)"
[ -n "$LISTING" ] || die "no result files under ${S3_RESULT_PATH}. Has the job finished?"

echo "======================================================"
echo "  Job    : ${JOBNAME}"
echo "  Source : ${S3_RESULT_PATH}"
echo "  Target : ${OUTPUT_DIR}"
echo "======================================================"

if [ "$DRY_RUN" = true ]; then
    aws s3 ls "$S3_RESULT_PATH" --recursive --human-readable --summarize
    exit 0
fi

mkdir -p "$OUTPUT_DIR"
aws s3 sync "$S3_RESULT_PATH" "$OUTPUT_DIR" --no-progress
FILE_COUNT="$(find "$OUTPUT_DIR" -type f | wc -l | tr -d ' ')"
info "Done: ${FILE_COUNT} file(s) in ${OUTPUT_DIR}"
