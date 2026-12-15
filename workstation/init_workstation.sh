#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Prepare the Amazon DCV (formerly NICE DCV) workstation that InfraForge created (ENABLE_WORKSTATION=true): install the
# FLUKA packages you provide, mount the results bucket read-only, and put the job scripts of this
# sample on the PATH. Run it ON the workstation, as root, through Session Manager.
#
# Before you run it, from your own machine:
#   aws s3 cp <fluka .deb files> s3://BUCKET/fluka/packages/        (Flair .deb files too, if you use Flair)
#   aws s3 sync scripts/ s3://BUCKET/fluka/tools/scripts/
#   aws s3 cp .state/stack.env s3://BUCKET/fluka/tools/stack.env
#
# Usage (on the workstation):
#   sudo S3_BUCKET=BUCKET bash init_workstation.sh
#   sudo S3_BUCKET=BUCKET PACKAGE_SHA256SUMS=/path/to/sums.txt bash init_workstation.sh   (checks the .deb files)
#
# The desktop login (Amazon DCV, port 8443) is the system password of the desktop user (ubuntu).
# InfraForge's workstation module sets a fixed, publicly known password at first boot. Step 4 below
# replaces it: it asks you for a new one when you run this script in a terminal, and otherwise
# locks the password, so nobody can log in until you run `sudo passwd ubuntu`. Do not open port 8443
# to a network; reach the desktop through Session Manager port forwarding (see the end of the output).
set -euo pipefail

S3_BUCKET="${S3_BUCKET:-}"
DESKTOP_USER="${DESKTOP_USER:-ubuntu}"
# Optional: a file on this machine with lines "<sha256>  <file name>" for the .deb files you uploaded.
PACKAGE_SHA256SUMS="${PACKAGE_SHA256SUMS:-}"
# Pinned versions of what this script downloads and installs as root.
AWSCLI_VERSION="2.22.0"          # the same version as container/Dockerfile
MOUNTPOINT_VERSION="1.26.0"
# Fingerprints of the signing keys, from the AWS documentation (verify them there before you trust this script):
#   https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
#   https://docs.aws.amazon.com/AmazonS3/latest/userguide/mountpoint-installation.html
AWSCLI_KEY_FPR="FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C"
MOUNTPOINT_KEY_FPRS="8AEF E705 EBE3 29C0 948C 75A6 6F1C 3B3A EF4B 030B;673F E406 1506 BB46 9A0E F857 BE39 7A52 B086 DA5A"
TOOLS_DIR="/opt/fluka-batch"
LOG_FILE="/var/log/fluka-workstation-setup.log"
# The first boot of the instance may still hold the package lock; wait for it instead of failing.
APT=(apt-get -o DPkg::Lock::Timeout=900 -y)

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"
[[ "$S3_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "set S3_BUCKET to the bucket of the deployment"
[[ "$DESKTOP_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid DESKTOP_USER"
id "$DESKTOP_USER" >/dev/null 2>&1 || die "user ${DESKTOP_USER} does not exist"

TOKEN="$(curl -fsS -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')"
REGION="$(curl -fsS -H "X-aws-ec2-metadata-token: ${TOKEN}" http://169.254.169.254/latest/meta-data/placement/region)"
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
log "Region ${REGION}, bucket ${S3_BUCKET}"

log "Step 0/6: waiting for the first-boot setup of the instance (InfraForge installs the desktop and DCV)"
cloud-init status --wait >/dev/null 2>&1 || true

log "Step 1/6: system packages"
export DEBIAN_FRONTEND=noninteractive
"${APT[@]}" update
"${APT[@]}" install gfortran libgfortran5 libquadmath0 python3-tk unzip curl jq gnupg

# Verify a download against a detached signature with a temporary keyring. The key must have one of
# the given fingerprints. usage: verify_signature KEY_FILE "FPR[;FPR...]" SIGNATURE FILE
verify_signature() {
    local key_file="$1" fingerprints="$2" signature="$3" file="$4" home found fpr
    home="$(mktemp -d /tmp/gnupg.XXXXXX)"; chmod 700 "$home"
    gpg --homedir "$home" --batch --quiet --import "$key_file" 2>/dev/null || { rm -rf "$home"; return 1; }
    found="$(gpg --homedir "$home" --batch --with-colons --fingerprint 2>/dev/null | awk -F: '$1=="fpr"{print $10}')"
    # Several fingerprints are separated by ";". The documentation writes them in groups of four.
    local IFS=';'
    for fpr in $fingerprints; do
        fpr="${fpr// /}"
        if printf '%s\n' "$found" | grep -qx "$fpr"; then
            gpg --homedir "$home" --batch --quiet --status-fd 1 --verify "$signature" "$file" 2>/dev/null \
                | grep -q '^\[GNUPG:\] VALIDSIG ' && { rm -rf "$home"; return 0; }
        fi
    done
    rm -rf "$home"; return 1
}

log "Step 2/6: AWS CLI v2 ${AWSCLI_VERSION} (skipped when present), signature checked"
if ! command -v aws >/dev/null 2>&1; then
    work="$(mktemp -d /tmp/awscli.XXXXXX)"
    cli_url="https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m)-${AWSCLI_VERSION}.zip"
    curl -fsS "$cli_url" -o "${work}/awscliv2.zip"
    curl -fsS "${cli_url}.sig" -o "${work}/awscliv2.sig"
    cat > "${work}/awscli-public-key.asc" <<'AWSCLI_KEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mQINBF2Cr7UBEADJZHcgusOJl7ENSyumXh85z0TRV0xJorM2B/JL0kHOyigQluUG
ZMLhENaG0bYatdrKP+3H91lvK050pXwnO/R7fB/FSTouki4ciIx5OuLlnJZIxSzx
PqGl0mkxImLNbGWoi6Lto0LYxqHN2iQtzlwTVmq9733zd3XfcXrZ3+LblHAgEt5G
TfNxEKJ8soPLyWmwDH6HWCnjZ/aIQRBTIQ05uVeEoYxSh6wOai7ss/KveoSNBbYz
gbdzoqI2Y8cgH2nbfgp3DSasaLZEdCSsIsK1u05CinE7k2qZ7KgKAUIcT/cR/grk
C6VwsnDU0OUCideXcQ8WeHutqvgZH1JgKDbznoIzeQHJD238GEu+eKhRHcz8/jeG
94zkcgJOz3KbZGYMiTh277Fvj9zzvZsbMBCedV1BTg3TqgvdX4bdkhf5cH+7NtWO
lrFj6UwAsGukBTAOxC0l/dnSmZhJ7Z1KmEWilro/gOrjtOxqRQutlIqG22TaqoPG
fYVN+en3Zwbt97kcgZDwqbuykNt64oZWc4XKCa3mprEGC3IbJTBFqglXmZ7l9ywG
EEUJYOlb2XrSuPWml39beWdKM8kzr1OjnlOm6+lpTRCBfo0wa9F8YZRhHPAkwKkX
XDeOGpWRj4ohOx0d2GWkyV5xyN14p2tQOCdOODmz80yUTgRpPVQUtOEhXQARAQAB
tCFBV1MgQ0xJIFRlYW0gPGF3cy1jbGlAYW1hem9uLmNvbT6JAlQEEwEIAD4CGwMF
CwkIBwIGFQoJCAsCBBYCAwECHgECF4AWIQT7Xbd/1cEYuAURraimMQrMRnJHXAUC
akV0ygUJDqP4lQAKCRCmMQrMRnJHXFHjD/9eyZLYcKuQOlLvtqSDtUBiEZf6ZZjM
i3ygYH8rJNtuToUH+HvSpe819urJCquXhDrlK6N+aqW0hCLtNABJG/vsafIgvIYJ
hSGgpgtNnQyMV1jViRWqPjbouw8OkYKBThUfT1i2Y+wn58ifs6ODBCmTexWtXspA
Si+Gt49xDOW0APmbOPnI+a4HJW6tVEo6MWS0WjzpiBayR3d1A4pt4YrPfSdDgpLo
h2SLQqlRqvvVZJaWBjhkErNFpfsBA06sDcPEOb0G8LBUbR4WOcdvhe5LubJbZuxC
AG9kNPCVeQP1ixwjgjXKysaxeQ6rv0VzIQgRp6tLVLWhy6AKDNvLjFSsmXZ1Wl08
Y/RlOHXlzLuQMRE6sR1wOdRxc9TsrNWTGiBK65cvSWOy03JeBkQQ8pesqltiyxI9
U21kkgiXtTSKNGfKK8pO27D81YANhRqPK7iTp6kuFiY2WtOg90KTMNlIT+Ff85Y2
b1rHj6Z0SrCkJujhWk3IBPic/wJgz01LEc/OAdUPlby90RJZcIBhSlWhT7mXnXIO
c0HWlNQrns2s3CTyYwZSiSlYe9ApeLwhjDo8NhbFuCAy61l6O5UsR4AfZxx/rGKv
2wFb1/RN/P4gNe6vmxZAPjR0AQcwD3tc2McimOLr/22kmPz8IH3I0X7WoSFr0Biz
E91G7bb0hOb/cA==
=knv7
-----END PGP PUBLIC KEY BLOCK-----
AWSCLI_KEY
    verify_signature "${work}/awscli-public-key.asc" "$AWSCLI_KEY_FPR" "${work}/awscliv2.sig" "${work}/awscliv2.zip" \
        || die "the signature of the AWS CLI download did not verify; nothing was installed"
    unzip -q "${work}/awscliv2.zip" -d "$work"
    "${work}/aws/install" --update    # --update also covers a copy that exists but is not on the PATH
    rm -rf "$work"
fi

log "Step 3/6: FLUKA (and Flair) from s3://${S3_BUCKET}/fluka/packages/"
work="$(mktemp -d /tmp/fluka-packages.XXXXXX)"
aws s3 cp "s3://${S3_BUCKET}/fluka/packages/" "$work/" --recursive --exclude "*" --include "*.deb" --no-progress
shopt -s nullglob
debs=("$work"/*.deb)
shopt -u nullglob
[ "${#debs[@]}" -gt 0 ] || die "no .deb files under s3://${S3_BUCKET}/fluka/packages/ (download FLUKA from https://fluka.cern yourself)"
# The packages are installed as root. If you give the checksums you computed before you uploaded them,
# every file must be listed and must match; the script stops before it installs anything otherwise.
if [ -n "$PACKAGE_SHA256SUMS" ]; then
    [ -f "$PACKAGE_SHA256SUMS" ] || die "PACKAGE_SHA256SUMS ${PACKAGE_SHA256SUMS} is not a file"
    for deb in "${debs[@]}"; do
        expected="$(awk -v f="$(basename "$deb")" '$2==f||$2=="*"f{print $1}' "$PACKAGE_SHA256SUMS" | head -1)"
        [ -n "$expected" ] || die "$(basename "$deb") is not listed in ${PACKAGE_SHA256SUMS}"
        [ "$(sha256sum "$deb" | cut -d' ' -f1)" = "$expected" ] || die "checksum mismatch for $(basename "$deb"); nothing was installed"
    done
    log "  checksums match for ${#debs[@]} package(s)"
else
    log "  no PACKAGE_SHA256SUMS given: the packages are installed as they are in the bucket"
fi
# apt installs a local .deb together with its dependencies. Names are sorted, so fluka-pw-* comes first.
for deb in "${debs[@]}"; do
    log "  installing $(basename "$deb")"
    "${APT[@]}" install "$deb"
done
rm -rf "$work"
[ -x /usr/local/fluka/bin/rfluka ] || die "rfluka was not installed; check the packages"
cat > /etc/profile.d/fluka.sh <<'PROFILE'
export FLUPRO=/usr/local/fluka
export FLUFOR=gfortran
export PATH="$PATH:/usr/local/fluka/bin"
PROFILE
command -v flair >/dev/null 2>&1 || log "  Flair is not installed; add its .deb files to the packages prefix and run this script again"

log "Step 4/6: desktop login and Amazon DCV console session"
# The desktop login is the system password of ${DESKTOP_USER}. InfraForge's workstation module sets a
# fixed, public one at first boot, so never keep it: set a new one now, or lock the account's password.
if [ -t 0 ]; then
    log "  set the desktop password of ${DESKTOP_USER} (this is the Amazon DCV login):"
    passwd "$DESKTOP_USER" || die "the password of ${DESKTOP_USER} was not changed; run this script again"
else
    passwd -l "$DESKTOP_USER" >/dev/null
    log "  no terminal: the password of ${DESKTOP_USER} is locked. Run 'sudo passwd ${DESKTOP_USER}' before the first desktop login."
fi
systemctl is-active --quiet dcvserver || systemctl start dcvserver
# InfraForge's workstation module may already have created a session for the desktop user.
if dcv list-sessions 2>/dev/null | grep -q "owner:${DESKTOP_USER}"; then
    log "  an Amazon DCV session of ${DESKTOP_USER} already exists"
else
    dcv create-session --type virtual --owner "$DESKTOP_USER" --name fluka fluka \
        || log "  could not create a session; create one by hand (dcv create-session)"
fi

log "Step 5/6: Mountpoint for Amazon S3 ${MOUNTPOINT_VERSION} (signature checked), results mounted read-only at /mnt/s3/results"
work="$(mktemp -d /tmp/mountpoint.XXXXXX)"
case "$(uname -m)" in aarch64) mp_arch=arm64 ;; *) mp_arch=x86_64 ;; esac
mp_base="https://s3.amazonaws.com/mountpoint-s3-release"
mp_file="mount-s3-${MOUNTPOINT_VERSION}-${mp_arch}.deb"
curl -fsS "${mp_base}/${MOUNTPOINT_VERSION}/${mp_arch}/${mp_file}" -o "${work}/${mp_file}"
curl -fsS "${mp_base}/${MOUNTPOINT_VERSION}/${mp_arch}/${mp_file}.asc" -o "${work}/${mp_file}.asc"
curl -fsS "${mp_base}/public_keys/KEYS" -o "${work}/KEYS"
verify_signature "${work}/KEYS" "$MOUNTPOINT_KEY_FPRS" "${work}/${mp_file}.asc" "${work}/${mp_file}" \
    || die "the signature of the Mountpoint package did not verify; nothing was installed"
"${APT[@]}" install "${work}/${mp_file}"
rm -rf "$work"
mkdir -p /mnt/s3/results
grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null || echo user_allow_other >> /etc/fuse.conf
# Replace an older entry of this script, if any, so the script can be run again.
sed -i '\# /mnt/s3/results #d' /etc/fstab
echo "s3://${S3_BUCKET}/fluka/results/ /mnt/s3/results mount-s3 _netdev,nosuid,nodev,nofail,ro,allow-other 0 0" >> /etc/fstab
systemctl daemon-reload
mount /mnt/s3/results || log "  mounting failed now; it is retried at the next boot"

log "Step 6/6: job scripts of this sample"
install -d -m 755 "${TOOLS_DIR}/scripts" "${TOOLS_DIR}/.state"
aws s3 cp "s3://${S3_BUCKET}/fluka/tools/scripts/" "${TOOLS_DIR}/scripts/" --recursive --no-progress
aws s3 cp "s3://${S3_BUCKET}/fluka/tools/stack.env" "${TOOLS_DIR}/.state/stack.env" --no-progress
chmod 755 "${TOOLS_DIR}"/scripts/*.sh
# Small wrappers instead of symlinks: the scripts find lib.sh next to their own real path.
for tool in submit_job.sh download_results.sh cancel_job.sh; do
    rm -f "/usr/local/bin/${tool}"    # never write through an old symlink
    printf '#!/bin/sh\nexec %s/scripts/%s "$@"\n' "$TOOLS_DIR" "$tool" > "/usr/local/bin/${tool}"
    chmod 755 "/usr/local/bin/${tool}"
done

log "Done. Connect with:"
log "  aws ssm start-session --target <INSTANCE_ID> --document-name AWS-StartPortForwardingSession \\"
log "      --parameters '{\"portNumber\":[\"8443\"],\"localPortNumber\":[\"8443\"]}'"
log "then open https://localhost:8443 in a browser."
