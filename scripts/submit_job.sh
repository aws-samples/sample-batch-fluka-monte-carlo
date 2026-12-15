#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Upload a FLUKA input (and optional Fortran user routines / data files) to S3 and submit
# an AWS Batch array job. Child N runs with random seed N+1.
#
# Usage: scripts/submit_job.sh -n JOBNAME -i INPUT.inp [options]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
    cat <<'USAGE'
Submit a FLUKA simulation as an AWS Batch array job.

Usage: scripts/submit_job.sh -n JOBNAME -i INPUT.inp [options]

Options:
  -n JOBNAME      job name, used in the S3 paths (letters, digits, _ and -; default: fluka)
  -i INPUT_FILE   local FLUKA input file, must end in .inp (default: ./input.inp)
  -f DIR          directory with *.f user routines and run-time data files; its top level
                  is uploaded (default: none, only the input file is uploaded)
  -a ARRAY_SIZE   number of parallel children, 2-10000 (default: 1 = a single job)
  -c CYCLES       rfluka cycles per child (default: 5)
  -b BUCKET       S3 bucket (default: the one from .state/stack.env)
  -q QUEUE        job queue (default: the Spot queue)
  -d JOB_DEF      job definition (default: the one from .state/stack.env)
  -V VCPUS        override vCPUs of the job definition
  -G MEMORY_MIB   override memory (MiB) of the job definition
  -N              dry run: show what would be uploaded and submitted, change nothing
  -h              show this help

Examples:
  scripts/submit_job.sh -n water1 -i examples/proton_water.inp -a 10 -c 2
  scripts/submit_job.sh -n water_usr -i examples/proton_water_usrini.inp -f examples/user_routine -a 4 -c 1
USAGE
}

JOBNAME="fluka"
INPUT_FILE="./input.inp"
FORTRAN_DIR=""
ARRAY_SIZE=1
CYCLES=5
BUCKET=""
QUEUE=""
JOB_DEF=""
VCPUS=""
MEMORY=""
DRY_RUN=false

[ "${1:-}" = "--help" ] && { usage; exit 0; }
while getopts "n:i:f:a:c:b:q:d:V:G:Nh" opt; do
    case "$opt" in
        n) JOBNAME="$OPTARG" ;;
        i) INPUT_FILE="$OPTARG" ;;
        f) FORTRAN_DIR="$OPTARG" ;;
        a) ARRAY_SIZE="$OPTARG" ;;
        c) CYCLES="$OPTARG" ;;
        b) BUCKET="$OPTARG" ;;
        q) QUEUE="$OPTARG" ;;
        d) JOB_DEF="$OPTARG" ;;
        V) VCPUS="$OPTARG" ;;
        G) MEMORY="$OPTARG" ;;
        N) DRY_RUN=true ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
load_config
load_state
BUCKET="${BUCKET:-${FLUKA_S3_BUCKET:-}}"
QUEUE="${QUEUE:-${FLUKA_SPOT_QUEUE:-}}"
JOB_DEF="${JOB_DEF:-${FLUKA_SIM_JOB_DEF:-}}"

# ---- validate everything before it is used in a path, a command or a JSON string
valid_name "$JOBNAME" || die "invalid JOBNAME '${JOBNAME}': use letters, digits, _ and - (1-128 characters)"
[ -n "$BUCKET" ] || die "no S3 bucket: use -b, or run scripts/deploy.sh first"
valid_bucket "$BUCKET" || die "invalid bucket name: ${BUCKET}"
[ -n "$QUEUE" ] || die "no job queue: use -q, or run scripts/deploy.sh first"
[ -n "$JOB_DEF" ] || die "no job definition: use -d, or run scripts/deploy.sh first"
[[ "$QUEUE" =~ ^[A-Za-z0-9_:/.-]{1,255}$ ]] || die "invalid queue: ${QUEUE}"
[[ "$JOB_DEF" =~ ^[A-Za-z0-9_:/.-]{1,255}$ ]] || die "invalid job definition: ${JOB_DEF}"
is_uint "$ARRAY_SIZE" 1 10000 || die "ARRAY_SIZE must be a number from 1 to 10000"
is_uint "$CYCLES" 1 1000 || die "CYCLES must be a number from 1 to 1000"
[ -z "$VCPUS" ] || is_uint "$VCPUS" 1 256 || die "VCPUS must be a number from 1 to 256"
[ -z "$MEMORY" ] || is_uint "$MEMORY" 512 1048576 || die "MEMORY must be a number of MiB, at least 512"
[ -f "$INPUT_FILE" ] || die "input file not found: ${INPUT_FILE}"
ORIGINAL_FILENAME="$(basename "$INPUT_FILE")"
[[ "$ORIGINAL_FILENAME" =~ ^[A-Za-z0-9._-]+\.inp$ ]] || die "the input file name must end in .inp and use only letters, digits, . _ - : '${ORIGINAL_FILENAME}'"
[ -z "$FORTRAN_DIR" ] || [ -d "$FORTRAN_DIR" ] || die "directory not found: ${FORTRAN_DIR}"

S3_JOB_PATH="s3://${BUCKET}/fluka/jobs/${JOBNAME}/"
S3_RESULT_PATH="s3://${BUCKET}/fluka/results/${JOBNAME}/"

echo "======================================================"
echo "  Upload input"
echo "  Input file : ${INPUT_FILE}"
if [ -n "$FORTRAN_DIR" ]; then
    echo "  Extra files: ${FORTRAN_DIR} (top level, without *.inp, *.o, *~, *.flair)"
else
    echo "  Extra files: none (use -f DIR for user routines and data files)"
fi
echo "  Target     : ${S3_JOB_PATH}"
echo "======================================================"

DRYRUN_FLAG=()
[ "$DRY_RUN" = true ] && DRYRUN_FLAG=(--dryrun)

aws s3 cp "$INPUT_FILE" "${S3_JOB_PATH}${ORIGINAL_FILENAME}" --no-progress ${DRYRUN_FLAG[@]+"${DRYRUN_FLAG[@]}"}
if [ -n "$FORTRAN_DIR" ]; then
    aws s3 cp "$FORTRAN_DIR" "$S3_JOB_PATH" \
        --recursive \
        --exclude "*/*" \
        --exclude "*~" \
        --exclude "*.flair" \
        --exclude "*.flair~" \
        --exclude "*.o" \
        --exclude "*.inp" \
        --no-progress ${DRYRUN_FLAG[@]+"${DRYRUN_FLAG[@]}"}
fi

OVERRIDES="\"command\":[\"simulate\"],\"environment\":["
OVERRIDES+="{\"name\":\"JOB_NAME\",\"value\":\"${JOBNAME}\"},"
OVERRIDES+="{\"name\":\"CYCLES\",\"value\":\"${CYCLES}\"},"
OVERRIDES+="{\"name\":\"S3_BUCKET\",\"value\":\"${BUCKET}\"},"
OVERRIDES+="{\"name\":\"INPUT_FILENAME\",\"value\":\"${ORIGINAL_FILENAME}\"}]"
RES=""
[ -n "$VCPUS" ] && RES+="{\"type\":\"VCPU\",\"value\":\"${VCPUS}\"}"
if [ -n "$MEMORY" ]; then
    [ -n "$RES" ] && RES+=","
    RES+="{\"type\":\"MEMORY\",\"value\":\"${MEMORY}\"}"
fi
[ -n "$RES" ] && OVERRIDES+=",\"resourceRequirements\":[${RES}]"
CONTAINER_OVERRIDES="{${OVERRIDES}}"

SUBMIT_ARGS=(--job-name "${JOBNAME}-simulate" --job-queue "$QUEUE" --job-definition "$JOB_DEF"
             --container-overrides "$CONTAINER_OVERRIDES")
if [ "$ARRAY_SIZE" -gt 1 ]; then
    SUBMIT_ARGS+=(--array-properties "size=${ARRAY_SIZE}")
fi

echo "======================================================"
echo "  Submit array job"
echo "  Queue      : ${QUEUE}"
echo "  Definition : ${JOB_DEF}"
echo "  Array size : ${ARRAY_SIZE}"
echo "  Cycles     : ${CYCLES}"
echo "======================================================"

if [ "$DRY_RUN" = true ]; then
    info "Dry run: would run: aws batch submit-job ${SUBMIT_ARGS[*]}"
    exit 0
fi

JOB_ID="$(aws batch submit-job "${SUBMIT_ARGS[@]}" --query jobId --output text)"

echo "  Job ID: ${JOB_ID}"
echo ""
echo "  Results will appear in: ${S3_RESULT_PATH}"
echo "  Status : aws batch describe-jobs --jobs ${JOB_ID} --query 'jobs[0].[status,arrayProperties.statusSummary]' --output json"
echo "  Fetch  : scripts/download_results.sh ${JOBNAME}"
echo "  Cancel : scripts/cancel_job.sh ${JOBNAME} --yes"
