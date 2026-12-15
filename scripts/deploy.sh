#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Deploy the infrastructure with InfraForge (https://github.com/awslabs/InfraForge): a VPC, the
# AWS Batch compute environments, queues and job definition, an ECR repository for the FLUKA image,
# and optionally an Amazon DCV workstation. Then write .state/stack.env for the other scripts.
#
# Usage: scripts/deploy.sh [--dry-run] [--yes] [--create-bucket] [-h]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INFRAFORGE_INSTALLER_URL="https://aws-hpc-builder.s3.amazonaws.com/project/apps/ifmanager.sh"

usage() {
    cat <<'USAGE'
Deploy the FLUKA on AWS Batch infrastructure with InfraForge.

Usage: scripts/deploy.sh [--dry-run] [--yes] [--create-bucket] [-h]

Settings come from config.env (see config.env.example) or the environment:
  AWS_REGION             required, no default (so nothing is deployed to a Region by accident)
  AWS_PROFILE            optional named profile
  STACK_NAME             default: sample-fluka-batch (the name "aws-infra-forge" is refused: it is
                         InfraForge's own default and may already be in use in your account)
  S3_BUCKET              bucket for inputs and results; must exist unless --create-bucket is used
  IMAGE_TAG              default: 4.5.2
  INSTANCE_TYPES         default: c5.xlarge,c5.2xlarge,c5.4xlarge
  MAX_VCPUS              default: 256 (CPU compute environment)
  ENABLE_GPU_POOL        default: false (adds a g4dn compute environment and queue)
  ENABLE_WORKSTATION     default: false (adds an Amazon DCV workstation, reached through SSM)
  INFRAFORGE_DIR         default: .infraforge in this checkout, where the precompiled InfraForge
                         release is downloaded. To use your own build of InfraForge instead, set it
                         to the absolute path of the directory that holds the built `infraforge`
                         binary (cmd/infraforge of a source checkout, see the README). The binary
                         is used as is; the generated config.json is written into that directory,
                         where InfraForge reads it.

Options:
  --dry-run        check the settings, write the InfraForge config to a temporary file, change nothing
  --yes            do not ask for confirmation (required when there is no terminal)
  --create-bucket  create a private S3 bucket named after the stack, account and Region
  -h, --help       show this help

InfraForge needs Node.js, npm and the AWS CDK CLI (npm install -g aws-cdk) on this machine.
Use a Region where you have not deployed anything with InfraForge or CDK before if you are not
sure what the stack will touch: this script only creates the resources of its own stack, but
cdk bootstrap adds the shared CDKToolkit stack when the Region has none.
USAGE
}

DRY_RUN=false
ASSUME_YES=false
CREATE_BUCKET=false
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        --yes) ASSUME_YES=true ;;
        --create-bucket) CREATE_BUCKET=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

load_config
require_region
[ "${ENABLE_AI_ASSISTANT:-false}" != true ] || die "ENABLE_AI_ASSISTANT was removed from this sample (see \"Left out on purpose\" in the README)"
STACK_NAME="${STACK_NAME:-sample-fluka-batch}"
IMAGE_TAG="${IMAGE_TAG:-4.5.2}"
INSTANCE_TYPES="${INSTANCE_TYPES:-c5.xlarge,c5.2xlarge,c5.4xlarge}"
MAX_VCPUS="${MAX_VCPUS:-256}"
S3_BUCKET="${S3_BUCKET:-}"
ENABLE_GPU_POOL="${ENABLE_GPU_POOL:-false}"
ENABLE_WORKSTATION="${ENABLE_WORKSTATION:-false}"

# InfraForge: the precompiled release (downloaded below) or a build of your own.
if [ -n "${INFRAFORGE_DIR:-}" ]; then
    INFRAFORGE_OWN_BUILD=true
    [[ "$INFRAFORGE_DIR" =~ ^/[A-Za-z0-9_./-]{1,200}$ && "$INFRAFORGE_DIR" != *..* ]] \
        || die "INFRAFORGE_DIR must be an absolute path made of letters, digits, _ . / and - (no '..')"
    [ -d "$INFRAFORGE_DIR" ] || die "INFRAFORGE_DIR ${INFRAFORGE_DIR} is not a directory"
    [ -x "${INFRAFORGE_DIR}/infraforge" ] \
        || die "no executable infraforge in ${INFRAFORGE_DIR}: build it first (see the README), or leave INFRAFORGE_DIR unset to use the precompiled release"
else
    INFRAFORGE_OWN_BUILD=false
    INFRAFORGE_DIR="${REPO_DIR}/.infraforge"
fi

[[ "$STACK_NAME" =~ ^[A-Za-z][A-Za-z0-9-]{0,40}$ ]] || die "STACK_NAME must start with a letter and use letters, digits and hyphens only (max 41)"
[ "$STACK_NAME" != "aws-infra-forge" ] || die "STACK_NAME aws-infra-forge is InfraForge's own default name; choose another so an existing stack is never touched"
[[ "$IMAGE_TAG" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "IMAGE_TAG has unsupported characters"
[[ "$INSTANCE_TYPES" =~ ^[a-z0-9]+\.[a-z0-9]+(,[a-z0-9]+\.[a-z0-9]+)*$ ]] || die "INSTANCE_TYPES must be a comma separated list such as c5.xlarge,c5.2xlarge"
is_uint "$MAX_VCPUS" 1 10000 || die "MAX_VCPUS must be a number from 1 to 10000"
for flag in ENABLE_GPU_POOL ENABLE_WORKSTATION; do
    case "${!flag}" in true|false) ;; *) die "${flag} must be true or false" ;; esac
done

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || die "no valid AWS credentials"
if [ -z "$S3_BUCKET" ]; then
    [ "$CREATE_BUCKET" = true ] || die "S3_BUCKET is not set. Set it in config.env, or use --create-bucket."
    S3_BUCKET="${STACK_NAME}-data-${ACCOUNT_ID}-${AWS_REGION}"
    S3_BUCKET="$(printf '%s' "$S3_BUCKET" | tr '[:upper:]' '[:lower:]')"
fi
valid_bucket "$S3_BUCKET" || die "S3_BUCKET is not a valid bucket name: ${S3_BUCKET}"

# The ARN partition, computed once and used in every ARN below.
case "$AWS_REGION" in cn-*) PARTITION=aws-cn ;; us-gov-*) PARTITION=aws-us-gov ;; *) PARTITION=aws ;; esac

case "$AWS_REGION" in
    cn-*) REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com.cn" ;;
    *)    REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com" ;;
esac
REPOSITORY_NAME="${STACK_NAME}-fluka"
REPOSITORY_URI="${REGISTRY}/${REPOSITORY_NAME}"
CONTAINER_IMAGE="${REPOSITORY_URI}:${IMAGE_TAG}"

# Do not take over a name that is already in use.
if aws cloudformation describe-stacks --stack-name "$STACK_NAME" >/dev/null 2>&1; then
    if [ ! -f "$STATE_FILE" ] || ! grep -q "^FLUKA_STACK_NAME=${STACK_NAME}$" "$STATE_FILE"; then
        die "a stack named ${STACK_NAME} already exists in ${AWS_REGION} and was not created by this checkout; choose another STACK_NAME"
    fi
fi

GEN_ARGS=(--template "${REPO_DIR}/infraforge/config.template.json"
          --stack-name "$STACK_NAME" --region "$AWS_REGION" --bucket "$S3_BUCKET"
          --image "$CONTAINER_IMAGE" --instance-types "$INSTANCE_TYPES" --max-vcpus "$MAX_VCPUS")
[ "$ENABLE_GPU_POOL" = true ] && GEN_ARGS+=(--gpu)
[ "$ENABLE_WORKSTATION" = true ] && GEN_ARGS+=(--workstation)

echo "======================================================"
echo "  Deploy FLUKA on AWS Batch with InfraForge (sample)"
echo "  Account        : ${ACCOUNT_ID}"
echo "  Region         : ${AWS_REGION}"
echo "  Stack          : ${STACK_NAME}"
echo "  S3 bucket      : ${S3_BUCKET} ($([ "$CREATE_BUCKET" = true ] && echo 'will be created' || echo 'must exist'))"
echo "  ECR repository : ${REPOSITORY_NAME}"
echo "  Instance types : ${INSTANCE_TYPES}"
echo "  Max vCPUs      : ${MAX_VCPUS} (CPU compute environment)"
echo "  GPU pool       : ${ENABLE_GPU_POOL}   Workstation: ${ENABLE_WORKSTATION}"
if [ "$INFRAFORGE_OWN_BUILD" = true ]; then
    echo "  InfraForge     : your own build in ${INFRAFORGE_DIR}"
else
    echo "  InfraForge     : precompiled release (downloaded to ${INFRAFORGE_DIR} if missing)"
fi
echo "======================================================"

if [ "$DRY_RUN" = true ]; then
    TMP_CONFIG="$(mktemp)"
    python3 "${REPO_DIR}/infraforge/make_config.py" "${GEN_ARGS[@]}" --out "$TMP_CONFIG"
    info "InfraForge configuration written to ${TMP_CONFIG}"
    info "Dry run: nothing was created."
    exit 0
fi

for tool in node npm cdk curl python3 tar; do
    command -v "$tool" >/dev/null || die "${tool} is required. Install Node.js, then: npm install -g aws-cdk"
done

if [ "$ASSUME_YES" != true ]; then
    ask_yes_no "Create these resources in account ${ACCOUNT_ID}, Region ${AWS_REGION}?" \
        || die "not confirmed (use --yes when there is no terminal)"
fi

# A bucket this script created in an earlier run stays marked as created, so cleanup.sh still removes it.
BUCKET_CREATED=false
if [ -f "$STATE_FILE" ] && grep -q "^FLUKA_BUCKET_CREATED=true$" "$STATE_FILE" \
    && grep -q "^FLUKA_S3_BUCKET=${S3_BUCKET}$" "$STATE_FILE"; then
    BUCKET_CREATED=true
fi
if [ "$CREATE_BUCKET" = true ] && ! aws s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1; then
    info "Creating the private bucket ${S3_BUCKET}..."
    if [ "$AWS_REGION" = "us-east-1" ]; then
        aws s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    else
        aws s3api create-bucket --bucket "$S3_BUCKET" \
            --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
    fi
    aws s3api put-public-access-block --bucket "$S3_BUCKET" --public-access-block-configuration \
        BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    aws s3api put-bucket-encryption --bucket "$S3_BUCKET" --server-side-encryption-configuration \
        '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
    # Refuse requests that do not use TLS (the AWS CLI and SDKs always do).
    aws s3api put-bucket-policy --bucket "$S3_BUCKET" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"DenyInsecureTransport\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:${PARTITION}:s3:::${S3_BUCKET}\",\"arn:${PARTITION}:s3:::${S3_BUCKET}/*\"],\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}}]}"
    aws s3api put-bucket-tagging --bucket "$S3_BUCKET" \
        --tagging 'TagSet=[{Key=Project,Value=sample-batch-fluka-monte-carlo}]'
    BUCKET_CREATED=true
fi
aws s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || die "bucket ${S3_BUCKET} does not exist or is not accessible"
if [ "$BUCKET_CREATED" != true ]; then
    # A bucket you supplied is not changed. Tell the operator when it is not locked down.
    if ! aws s3api get-public-access-block --bucket "$S3_BUCKET" \
            --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' \
            --output text 2>/dev/null | grep -qv "False"; then
        warn "bucket ${S3_BUCKET} does not block all public access (or its setting cannot be read); check it before you store results there"
    fi
fi

if ! aws ecr describe-repositories --repository-names "$REPOSITORY_NAME" >/dev/null 2>&1; then
    info "Creating the private ECR repository ${REPOSITORY_NAME}..."
    aws ecr create-repository --repository-name "$REPOSITORY_NAME" \
        --image-scanning-configuration scanOnPush=true --encryption-configuration encryptionType=AES256 \
        --tags Key=Project,Value=sample-batch-fluka-monte-carlo >/dev/null
fi

# Spot compute environments need the EC2 Spot service-linked role (created once per account).
if ! aws iam get-role --role-name AWSServiceRoleForEC2Spot >/dev/null 2>&1; then
    info "Creating the EC2 Spot service-linked role (one time per account)..."
    aws iam create-service-linked-role --aws-service-name spot.amazonaws.com >/dev/null
fi

if [ ! -x "${INFRAFORGE_DIR}/infraforge" ]; then
    info "Installing InfraForge into ${INFRAFORGE_DIR} (installer: ${INFRAFORGE_INSTALLER_URL})"
    mkdir -p "$INFRAFORGE_DIR"
    curl -fsSL -o "${INFRAFORGE_DIR}/ifmanager.sh" "$INFRAFORGE_INSTALLER_URL"
    (cd "$INFRAFORGE_DIR" && bash ifmanager.sh)
fi
[ -x "${INFRAFORGE_DIR}/infraforge" ] || die "InfraForge installation failed"
info "InfraForge version: $("${INFRAFORGE_DIR}/infraforge" -version 2>&1 | head -1)"

python3 "${REPO_DIR}/infraforge/make_config.py" "${GEN_ARGS[@]}" --out "${INFRAFORGE_DIR}/config.json"

export CDK_DEFAULT_REGION="$AWS_REGION" CDK_DEFAULT_ACCOUNT="$ACCOUNT_ID"
if ! aws cloudformation describe-stacks --stack-name CDKToolkit >/dev/null 2>&1; then
    info "Bootstrapping CDK in ${AWS_REGION} (creates the shared CDKToolkit stack)..."
    cdk bootstrap "aws://${ACCOUNT_ID}/${AWS_REGION}"
fi

info "Deploying stack ${STACK_NAME} with InfraForge (10 to 15 minutes)..."
# Interactive runs keep the CDK default: it asks before it creates or widens IAM policies and
# security groups. Only --yes (no terminal) skips that question, after the summary above.
if [ "$ASSUME_YES" = true ]; then CDK_APPROVAL=never; else CDK_APPROVAL=broadening; fi
(cd "$INFRAFORGE_DIR" && cdk deploy "$STACK_NAME" --app ./infraforge --require-approval "$CDK_APPROVAL")

# InfraForge attaches AWS managed policies only. The job role gets NO managed policy (the ECS agent
# sends the container logs with the instance role), and an inline policy that follows the data
# flow of the sample and nothing else:
#   - read the inputs of a job:          fluka/jobs/*
#   - write the results:                 fluka/results/*
#   - write the build products of child 0 next to the inputs: fluka/jobs/*/exFluka and *.o
# Code that runs in a job (including a user Fortran routine) therefore cannot write to
# fluka/packages/ or fluka/tools/, which the workstation installs and runs as root.
# The inline policy is deleted together with the role when the stack is deleted.
NAME_PREFIX="$(printf '%s' "$STACK_NAME" | tr '[:upper:]' '[:lower:]')"
JOB_DEF="${NAME_PREFIX}-simulate-job-def"
JOB_ROLE_ARN="$(aws batch describe-job-definitions --job-definition-name "$JOB_DEF" --status ACTIVE \
    --query 'reverse(sort_by(jobDefinitions,&revision))[0].containerProperties.jobRoleArn' --output text)"
[ -n "$JOB_ROLE_ARN" ] && [ "$JOB_ROLE_ARN" != "None" ] || die "job definition ${JOB_DEF} not found after the deployment"
JOB_ROLE="${JOB_ROLE_ARN##*/}"
S3_ARN="arn:${PARTITION}:s3:::${S3_BUCKET}"
POLICY="$(render_job_policy "$S3_ARN")"
aws iam put-role-policy --role-name "$JOB_ROLE" --policy-name fluka-sample-data-access --policy-document "$POLICY"
info "Job role ${JOB_ROLE} reads s3://${S3_BUCKET}/fluka/jobs/ and writes fluka/results/ only."

# The workstation gets a small inline policy, also scoped: submit to this stack's queue and job
# definition, read job status, read the logs of the Batch job log group only, upload job inputs, read
# the packages, tools and results. It cannot
# write fluka/packages/ or fluka/tools/ (it installs from there), and it cannot read job inputs.
# The policy is deleted together with the role when the stack is deleted.
attach_instance_policy() { # attach_instance_policy ROLE_TAG POLICY_JSON
    local tag="$1" policy="$2" profile_arn profile role
    profile_arn="$(aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${STACK_NAME}/${tag}" "Name=instance-state-name,Values=pending,running" \
        --query 'Reservations[0].Instances[0].IamInstanceProfile.Arn' --output text)"
    [ -n "$profile_arn" ] && [ "$profile_arn" != "None" ] || die "no running instance tagged ${STACK_NAME}/${tag}"
    profile="${profile_arn##*/}"
    role="$(aws iam get-instance-profile --instance-profile-name "$profile" \
        --query 'InstanceProfile.Roles[0].RoleName' --output text)"
    aws iam put-role-policy --role-name "$role" --policy-name fluka-sample-access --policy-document "$policy"
    info "Role ${role} (host ${tag}) can submit to ${STACK_NAME} and use s3://${S3_BUCKET}/fluka/."
}
BATCH_ARN="arn:${PARTITION}:batch:${AWS_REGION}:${ACCOUNT_ID}"
LOGS_ARN="arn:${PARTITION}:logs:${AWS_REGION}:${ACCOUNT_ID}"
if [ "$ENABLE_WORKSTATION" = true ]; then
    attach_instance_policy nicedcv "$(render_workstation_policy "$S3_ARN" "$BATCH_ARN" "$LOGS_ARN" "$NAME_PREFIX" "$JOB_DEF")"
fi

QUEUE="${NAME_PREFIX}-cpu-queue"
umask 077
mkdir -p "$(dirname "$STATE_FILE")"
cat > "$STATE_FILE" <<STATE
# Written by scripts/deploy.sh. Read by the other scripts. Safe to delete; deploy again to recreate.
FLUKA_REGION=${AWS_REGION}
FLUKA_STACK_NAME=${STACK_NAME}
FLUKA_S3_BUCKET=${S3_BUCKET}
FLUKA_REPOSITORY_URI=${REPOSITORY_URI}
FLUKA_IMAGE_TAG=${IMAGE_TAG}
FLUKA_SPOT_QUEUE=${QUEUE}
FLUKA_SIM_JOB_DEF=${JOB_DEF}
FLUKA_LOG_GROUP=/aws/batch/job
FLUKA_BUCKET_CREATED=${BUCKET_CREATED}
FLUKA_ECR_REPOSITORY=${REPOSITORY_NAME}
STATE

info "Done. Settings saved to .state/stack.env"
echo "Next: put the FLUKA .deb packages in container/ and run scripts/build_and_push.sh"
