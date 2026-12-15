#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Build the FLUKA container image from the .deb packages you downloaded yourself and push it
# to the PRIVATE ECR repository created by deploy.sh. Never push the image to a public registry:
# the FLUKA licence does not allow redistribution.
#
# Usage: scripts/build_and_push.sh [-t TAG] [-h]
set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
    cat <<'USAGE'
Build the FLUKA image and push it to your private ECR repository.

Usage: scripts/build_and_push.sh [-t TAG] [-h]

  -t TAG   image tag (default: the tag chosen at deploy time, normally 4.5.2)
  -h       show this help

Needs: docker (with buildx for linux/amd64), AWS CLI, the FLUKA .deb files in container/,
and a finished scripts/deploy.sh run.
USAGE
}

TAG=""
while getopts "t:h" opt; do
    case "$opt" in
        t) TAG="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done

load_config
load_state
require_region
TAG="${TAG:-${FLUKA_IMAGE_TAG:-}}"
[ -n "${FLUKA_REPOSITORY_URI:-}" ] || die "no .state/stack.env: run scripts/deploy.sh first"
[[ "$TAG" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "invalid image tag: '${TAG}'"
if [ "$TAG" != "${FLUKA_IMAGE_TAG:-}" ]; then
    warn "tag '${TAG}' differs from the tag the job definition uses ('${FLUKA_IMAGE_TAG:-}'); jobs will not run this image until you redeploy with IMAGE_TAG=${TAG}"
fi

shopt -s nullglob
debs=("${REPO_DIR}"/container/*.deb)
shopt -u nullglob
[ "${#debs[@]}" -gt 0 ] || die "no .deb files in container/. Download FLUKA yourself from https://fluka.cern (registration and licence acceptance required) and see container/README.md"
command -v docker >/dev/null || die "docker is not installed"
docker info >/dev/null 2>&1 || die "the docker daemon is not running"

REGISTRY="${FLUKA_REPOSITORY_URI%%/*}"
FULL_IMAGE="${FLUKA_REPOSITORY_URI}:${TAG}"

echo "======================================================"
echo "  Build and push the FLUKA image"
echo "  Image : ${FULL_IMAGE}"
echo "  Debs  : ${#debs[@]} package(s) from container/"
echo "======================================================"

aws ecr get-login-password --region "$AWS_REGION" \
    | docker login --username AWS --password-stdin "$REGISTRY"

docker build --platform linux/amd64 \
    --build-arg "BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    -t "$FULL_IMAGE" \
    "${REPO_DIR}/container"

docker push "$FULL_IMAGE"
info "Pushed ${FULL_IMAGE}"
