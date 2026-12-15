#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Shared helpers for the scripts in this directory. Source it, do not run it.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_FILE="${REPO_DIR}/.state/stack.env"
CONFIG_FILE="${REPO_DIR}/config.env"

CONFIG_KEYS="AWS_REGION AWS_PROFILE STACK_NAME IMAGE_TAG INSTANCE_TYPES MAX_VCPUS S3_BUCKET ENABLE_GPU_POOL ENABLE_WORKSTATION INFRAFORGE_DIR"
STATE_KEYS="FLUKA_REGION FLUKA_STACK_NAME FLUKA_S3_BUCKET FLUKA_REPOSITORY_URI FLUKA_IMAGE_TAG FLUKA_SPOT_QUEUE FLUKA_SIM_JOB_DEF FLUKA_LOG_GROUP FLUKA_BUCKET_CREATED FLUKA_ECR_REPOSITORY"

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

# parse_env_file FILE "ALLOWED KEYS"
# Reads KEY=VALUE lines. Unknown keys and unusual characters are rejected (the file is never
# sourced, so it cannot run code). A variable already set in the environment wins over the file.
parse_env_file() {
    local file="$1" allowed=" $2 " line key val n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in *=*) ;; *) die "${file}:${n}: expected KEY=VALUE" ;; esac
        key="${line%%=*}"
        val="${line#*=}"
        case "$allowed" in *" ${key} "*) ;; *)
            [ "$key" != "ENABLE_AI_ASSISTANT" ] || die "${file}:${n}: ENABLE_AI_ASSISTANT was removed from this sample (see \"Left out on purpose\" in the README); delete the line"
            die "${file}:${n}: unknown key '${key}'" ;; esac
        val="${val%\"}"
        val="${val#\"}"
        [[ "$val" =~ ^[A-Za-z0-9_.,:/@-]*$ ]] || die "${file}:${n}: unsupported character in the value of ${key}"
        if [ -z "${!key+x}" ]; then
            printf -v "$key" '%s' "$val"
            export "${key?}"
        fi
    done < "$file"
}

load_config() {
    if [ -f "$CONFIG_FILE" ]; then parse_env_file "$CONFIG_FILE" "$CONFIG_KEYS"; fi
    if [ -n "${AWS_PROFILE:-}" ]; then export AWS_PROFILE; fi
}

# Inline IAM policy documents, one JSON document each. deploy.sh attaches them; the offline tests
# render them and check the statements.
# render_job_policy S3_BUCKET_ARN
render_job_policy() {
    local s3="$1"
    cat <<POLICY_JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"ListSamplePrefix","Effect":"Allow","Action":"s3:ListBucket","Resource":"${s3}","Condition":{"StringLike":{"s3:prefix":["fluka/*"]}}},
 {"Sid":"ReadJobInputs","Effect":"Allow","Action":"s3:GetObject","Resource":"${s3}/fluka/jobs/*"},
 {"Sid":"WriteResultsAndBuildProducts","Effect":"Allow","Action":"s3:PutObject","Resource":["${s3}/fluka/results/*","${s3}/fluka/jobs/*/exFluka","${s3}/fluka/jobs/*/*.o"]}]}
POLICY_JSON
}

# render_workstation_policy S3_BUCKET_ARN BATCH_ARN LOGS_ARN NAME_PREFIX JOB_DEFINITION_NAME
render_workstation_policy() {
    local s3="$1" batch="$2" logs="$3" prefix="$4" jobdef="$5"
    cat <<POLICY_JSON
{"Version":"2012-10-17","Statement":[
 {"Sid":"SubmitToThisStackOnly","Effect":"Allow","Action":"batch:SubmitJob","Resource":["${batch}:job-queue/${prefix}-cpu-queue","${batch}:job-definition/${jobdef}","${batch}:job-definition/${jobdef}:*"]},
 {"Sid":"JobStatus","Effect":"Allow","Action":["batch:DescribeJobs","batch:ListJobs","batch:DescribeJobQueues","batch:DescribeJobDefinitions"],"Resource":"*"},
 {"Sid":"StopJobs","Effect":"Allow","Action":["batch:TerminateJob","batch:CancelJob"],"Resource":"${batch}:job/*"},
 {"Sid":"ReadBatchJobLogs","Effect":"Allow","Action":["logs:GetLogEvents","logs:FilterLogEvents","logs:DescribeLogStreams"],"Resource":"${logs}:log-group:/aws/batch/job:*"},
 {"Sid":"ListSamplePrefix","Effect":"Allow","Action":"s3:ListBucket","Resource":"${s3}","Condition":{"StringLike":{"s3:prefix":["fluka/*"]}}},
 {"Sid":"ReadPackagesToolsResults","Effect":"Allow","Action":"s3:GetObject","Resource":["${s3}/fluka/packages/*","${s3}/fluka/tools/*","${s3}/fluka/results/*"]},
 {"Sid":"UploadJobInputs","Effect":"Allow","Action":"s3:PutObject","Resource":"${s3}/fluka/jobs/*"}]}
POLICY_JSON
}

# load_state: values written by deploy.sh. Command line options override them afterwards.
load_state() {
    if [ -f "$STATE_FILE" ]; then parse_env_file "$STATE_FILE" "$STATE_KEYS"; fi
    if [ -n "${FLUKA_REGION:-}" ]; then
        AWS_REGION="${AWS_REGION:-$FLUKA_REGION}"
        export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
    fi
}

require_region() {
    [ -n "${AWS_REGION:-}" ] || die "AWS_REGION is not set. Set it in config.env or the environment (no default on purpose)."
    [[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "AWS_REGION looks wrong: ${AWS_REGION}"
    export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
}

# is_uint VALUE [MIN] [MAX]
is_uint() {
    local v="$1" min="${2:-0}" max="${3:-2147483647}"
    [[ "$v" =~ ^[0-9]{1,10}$ ]] || return 1
    [ "$((10#$v))" -ge "$min" ] && [ "$((10#$v))" -le "$max" ]
}

# valid_name VALUE : letters, digits, underscore, hyphen; 1-128 characters
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]{1,128}$ ]]; }

# valid_bucket VALUE : S3 bucket naming rules (lower case)
valid_bucket() { [[ "$1" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]]; }

# ask_yes_no PROMPT : returns 0 on y/Y; never prompts without a terminal
ask_yes_no() {
    [ -t 0 ] || return 1
    local reply
    read -r -p "$1 [y/N]: " reply
    [[ "$reply" == "y" || "$reply" == "Y" ]]
}

# delete_stack_with_retry STACK : delete a CloudFormation stack and wait. The VPC can fail to delete
# on the first try because the network interfaces of compute nodes are released a few minutes after
# the instances end; deleting again after a pause is the remedy. Up to three attempts.
delete_stack_with_retry() {
    local stack="$1" attempt
    for attempt in 1 2 3; do
        aws cloudformation delete-stack --stack-name "$stack"
        info "Waiting for stack ${stack} to be deleted (attempt ${attempt} of 3)..."
        if aws cloudformation wait stack-delete-complete --stack-name "$stack"; then
            return 0
        fi
        warn "Stack deletion failed; waiting 120 seconds before trying again."
        sleep 120
    done
    return 1
}
