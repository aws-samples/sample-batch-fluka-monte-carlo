#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Delete what scripts/deploy.sh created: the InfraForge stack, the ECR repository, and the S3 bucket
# when deploy.sh created it. Only the stack named in .state/stack.env is touched. The shared
# CDKToolkit stack (cdk bootstrap) is never deleted: other CDK projects may use it.
#
# Usage: scripts/cleanup.sh [--dry-run] [--yes]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
    cat <<'USAGE'
Delete the infrastructure created by scripts/deploy.sh.

Usage: scripts/cleanup.sh [--dry-run] [--yes]

  --dry-run   show what would be deleted, delete nothing
  --yes       really delete (required when there is no terminal)
  -h, --help  show this help

A bucket you provided yourself (S3_BUCKET) is left alone, including its data; delete the
fluka/ prefix by hand if you want it gone.
USAGE
}

DRY_RUN=false
ASSUME_YES=false
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        --yes) ASSUME_YES=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

load_config
load_state
require_region
[ -n "${FLUKA_STACK_NAME:-}" ] || die "no .state/stack.env: nothing to clean up"
[ "$FLUKA_STACK_NAME" != "aws-infra-forge" ] || die "refusing to delete a stack named aws-infra-forge"
aws cloudformation describe-stacks --stack-name "$FLUKA_STACK_NAME" >/dev/null 2>&1 \
    || die "stack ${FLUKA_STACK_NAME} not found in ${AWS_REGION}"

ACTIVE=0
for status in SUBMITTED PENDING RUNNABLE STARTING RUNNING; do
    n="$(aws batch list-jobs --job-queue "${FLUKA_SPOT_QUEUE}" --job-status "$status" --query 'length(jobSummaryList)' --output text)"
    ACTIVE=$((ACTIVE + n))
done
[ "$ACTIVE" -eq 0 ] || die "${ACTIVE} job(s) are still active. Cancel them first (scripts/cancel_job.sh)."

OBJECTS=0
if [ "${FLUKA_BUCKET_CREATED:-false}" = true ]; then
    OBJECTS="$(aws s3 ls "s3://${FLUKA_S3_BUCKET}/" --recursive --summarize | awk '/Total Objects/ {print $3}')"
fi

echo "======================================================"
echo "  Stack      : ${FLUKA_STACK_NAME} (${AWS_REGION}), with everything InfraForge created in it"
echo "  ECR        : repository ${FLUKA_ECR_REPOSITORY} and its images"
if [ "${FLUKA_BUCKET_CREATED:-false}" = true ]; then
    echo "  Bucket     : ${FLUKA_S3_BUCKET} (created by deploy.sh; ${OBJECTS:-0} objects will be deleted)"
else
    echo "  Bucket     : ${FLUKA_S3_BUCKET} (yours, not deleted)"
fi
echo "  Not touched: the CDKToolkit stack (shared by CDK projects)"
echo "======================================================"

if [ "$DRY_RUN" = true ]; then
    info "Dry run: nothing was deleted."
    exit 0
fi
if [ "$ASSUME_YES" != true ]; then
    ask_yes_no "Delete all of the above?" || die "not confirmed (use --yes when there is no terminal)"
fi

delete_stack_with_retry "$FLUKA_STACK_NAME" || die "the stack could not be deleted; see the CloudFormation events of ${FLUKA_STACK_NAME}"

if [ -n "${FLUKA_ECR_REPOSITORY:-}" ] && aws ecr describe-repositories --repository-names "$FLUKA_ECR_REPOSITORY" >/dev/null 2>&1; then
    aws ecr delete-repository --repository-name "$FLUKA_ECR_REPOSITORY" --force >/dev/null
    info "Deleted the ECR repository ${FLUKA_ECR_REPOSITORY}."
fi
if [ "${FLUKA_BUCKET_CREATED:-false}" = true ]; then
    aws s3 rm "s3://${FLUKA_S3_BUCKET}/" --recursive --only-show-errors
    aws s3api delete-bucket --bucket "$FLUKA_S3_BUCKET"
    info "Deleted the bucket ${FLUKA_S3_BUCKET}."
fi
rm -f "$STATE_FILE"
info "Deleted."
