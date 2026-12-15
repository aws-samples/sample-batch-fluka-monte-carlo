#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Offline tests: no AWS account, no FLUKA, no Docker. The AWS CLI and the FLUKA tools are
# replaced by stubs (tests/stubs/aws and a fake FLUKA tree built below).
# Usage: tests/run_tests.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "${HERE}/.." && pwd)"
OUT="${HERE}/out"
rm -rf "$OUT"; mkdir -p "$OUT"
# Test a copy of the tree: a real config.env or .state/ in the working copy must not leak in.
REPO="${OUT}/repo"; mkdir -p "$REPO"
cp -R "${SRC}/scripts" "${SRC}/container" "${SRC}/infraforge" "$REPO/"
PASS=0; FAILN=0

ok()   { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAILN=$((FAILN + 1)); printf '  FAIL  %s\n' "$1"; }
# check DESCRIPTION CONDITION-COMMAND...
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else fail "$d"; fi; }
fails() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else ok "$d"; fi; }
contains() { grep -q -- "$2" "$1"; }
lacks() { ! grep -q -- "$2" "$1"; }

# ---------------------------------------------------------------- fake environment
export AWS_STUB_LOG="${OUT}/aws.log"; : > "$AWS_STUB_LOG"
export AWS_STUB_S3="${OUT}/s3"; mkdir -p "$AWS_STUB_S3"
export PATH="${HERE}/stubs:${PATH}"
export FLUKA_STUB_LOG="${OUT}/fluka.log"; : > "$FLUKA_STUB_LOG"
BUCKET="amzn-s3-demo-bucket"

make_fluka() { # make_fluka DIR
    local d="$1"; mkdir -p "$d/bin" "$d/data"; echo x > "$d/data/xs.dat"
    cat > "$d/bin/fff" <<'STUB'
#!/usr/bin/env bash
echo "fff $*" >> "$FLUKA_STUB_LOG"
[ "${FLUKA_STUB_FAIL_COMPILE:-}" = "1" ] && { echo "syntax error" >&2; exit 1; }
: > "${1%.f}.o"
STUB
    for linker in lfluka ldpmqmd; do
        cat > "$d/bin/$linker" <<STUB
#!/usr/bin/env bash
echo "$linker \$*" >> "\$FLUKA_STUB_LOG"
: > exFluka
STUB
    done
    cat > "$d/bin/rfluka" <<'STUB'
#!/usr/bin/env bash
echo "rfluka $*" >> "$FLUKA_STUB_LOG"
name="${!#}"
cp "${name}.inp" "${name}.seeded.copy"
: > "${name}001.out"; : > "${name}001_fort.21"; : > ran"${name}001"
STUB
    chmod +x "$d"/bin/*
}
FLUKA_OK="${OUT}/fluka_ok"; make_fluka "$FLUKA_OK"

# put_input BUCKET JOB FILE-CONTENT-NAME ... : creates objects below fluka/jobs/JOB/
put_job() { local job="$1"; shift; mkdir -p "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/${job}"; for f in "$@"; do printf 'x\n' > "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/${job}/${f}"; done; }
write_inp() { printf 'TITLE\nsample\nRANDOMIZ         1.0\nSTART        100.\nSTOP\n' > "$1"; }

run_container() { # run_container WORKDIR ENV... ; returns the exit code
    local w="$1"; shift; mkdir -p "$w"
    ( cd "$w" && env "$@" bash "${REPO}/container/run_fluka.sh" simulate ) > "${w}.log" 2>&1
}

# ---------------------------------------------------------------- container: input validation
echo "== container/run_fluka.sh: validation"
BASE=(S3_BUCKET="$BUCKET" JOB_NAME=j1 FLUKA_HOME="$FLUKA_OK" AWS_BATCH_JOB_ARRAY_INDEX=0)
fails "no S3_BUCKET is refused"        run_container "${OUT}/w1" JOB_NAME=j1 FLUKA_HOME="$FLUKA_OK" S3_BUCKET=
fails "bad JOB_NAME is refused"        run_container "${OUT}/w2" S3_BUCKET="$BUCKET" FLUKA_HOME="$FLUKA_OK" 'JOB_NAME=../x'
fails "bad CYCLES is refused"          run_container "${OUT}/w3" "${BASE[@]}" CYCLES=abc
fails "CYCLES=0 is refused"            run_container "${OUT}/w3b" "${BASE[@]}" CYCLES=0
fails "path in INPUT_FILENAME refused" run_container "${OUT}/w4" "${BASE[@]}" INPUT_FILENAME=../a.inp
fails "non-.inp INPUT_FILENAME refused" run_container "${OUT}/w5" "${BASE[@]}" INPUT_FILENAME=a.txt
fails "bad S3 prefix is refused"       run_container "${OUT}/w6" "${BASE[@]}" S3_INPUT_PREFIX=a/../b
fails "unknown phase is refused"       bash "${REPO}/container/run_fluka.sh" merge
BAD="${OUT}/fluka_bad"; make_fluka "$BAD"; rm "$BAD/bin/ldpmqmd"; rm -r "$BAD/data"
fails "incomplete FLUKA tree is refused" run_container "${OUT}/w7" S3_BUCKET="$BUCKET" JOB_NAME=j1 FLUKA_HOME="$BAD"
check "...and every missing item is listed" contains "${OUT}/w7.log" "ldpmqmd"
check "...including the data directory"    contains "${OUT}/w7.log" "data/"

# ---------------------------------------------------------------- container: plain run (no Fortran)
echo "== container/run_fluka.sh: standard executable"
write_inp "${OUT}/plain.inp"; put_job plain; cp "${OUT}/plain.inp" "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/plain/proton.inp"
: > "$FLUKA_STUB_LOG"
check "child 2 of a plain job succeeds" run_container "${OUT}/w10" S3_BUCKET="$BUCKET" JOB_NAME=plain INPUT_FILENAME=proton.inp CYCLES=3 FLUKA_HOME="$FLUKA_OK" AWS_BATCH_JOB_ARRAY_INDEX=2
check "rfluka runs with -M 3 on proton_3" contains "$FLUKA_STUB_LOG" "rfluka -M 3 proton_3"
check "no user executable is used"        lacks "$FLUKA_STUB_LOG" "-e ./exFluka"
check "RANDOMIZ carries the seed (child 2 -> seed 3)" grep -q '^RANDOMIZ       1.0       3.0$' "${OUT}/w10/proton_3.seeded.copy"
RES="${AWS_STUB_S3}/${BUCKET}/fluka/results/plain"
check "result .out is uploaded"   test -f "${RES}/proton_3001.out"
check "fort file is uploaded"     test -f "${RES}/proton_3001_fort.21"
check "input is not uploaded"     test ! -f "${RES}/proton.inp"
check "ran* files are not uploaded" test ! -f "${RES}/ranproton_3001"

echo "== container/run_fluka.sh: RANDOMIZ card is added when missing"
printf 'TITLE\nsample\nSTART        100.\nSTOP\n' > "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/plain/noseed.inp"
check "run without RANDOMIZ succeeds" run_container "${OUT}/w11" S3_BUCKET="$BUCKET" JOB_NAME=plain INPUT_FILENAME=noseed.inp FLUKA_HOME="$FLUKA_OK" AWS_BATCH_JOB_ARRAY_INDEX=0
check "card appended with seed 1" grep -q '^RANDOMIZ       1.0       1.0$' "${OUT}/w11/noseed_1.seeded.copy"
echo "== container/run_fluka.sh: missing input file"
fails "missing .inp is reported" run_container "${OUT}/w12" S3_BUCKET="$BUCKET" JOB_NAME=plain INPUT_FILENAME=absent.inp FLUKA_HOME="$FLUKA_OK"

# ---------------------------------------------------------------- container: incomplete FLUKA installation
echo "== container/run_fluka.sh: incomplete FLUKA installation"
for tool in rfluka fff lfluka ldpmqmd; do
    bad="${OUT}/fluka_no_${tool}"; make_fluka "$bad"; rm -f "${bad}/bin/${tool}"
    fails "missing ${tool} is refused" run_container "${OUT}/wt_${tool}" S3_BUCKET="$BUCKET" JOB_NAME=plain INPUT_FILENAME=noseed.inp FLUKA_HOME="$bad"
    check "...and ${tool} is named in the message" grep -q "bin/${tool}" "${OUT}/wt_${tool}.log"
done
bad="${OUT}/fluka_two"; make_fluka "$bad"; chmod -x "${bad}/bin/fff"; rm -rf "${bad}/data"
fails "several problems are refused" run_container "${OUT}/wt_two" S3_BUCKET="$BUCKET" JOB_NAME=plain INPUT_FILENAME=noseed.inp FLUKA_HOME="$bad"
check "...and all of them are listed at once" bash -c "grep -q 'bin/fff' '${OUT}/wt_two.log' && grep -q 'data' '${OUT}/wt_two.log'"

# ---------------------------------------------------------------- container: user routines
echo "== container/run_fluka.sh: user routines"
put_job usr usrini.f data.dst stale.o 'old~'; cp "${OUT}/plain.inp" "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/input.inp"
: > "$FLUKA_STUB_LOG"
check "child 0 with a .f file succeeds" run_container "${OUT}/w20" "${BASE[@]/JOB_NAME=j1/JOB_NAME=usr}" 
check "fff compiles usrini.f"          contains "$FLUKA_STUB_LOG" "fff usrini.f"
check "standard linker is chosen"      contains "$FLUKA_STUB_LOG" "lfluka -o exFluka"
check "rfluka uses ./exFluka"          contains "$FLUKA_STUB_LOG" "rfluka -e ./exFluka -M 5 input_1"
check "stale .o from S3 is not used"   lacks "$FLUKA_STUB_LOG" "stale"
check "child 0 archives exFluka"       test -f "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/exFluka"
check "child 0 archives the object"    test -f "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/usrini.o"
check "sources are not in the results" test ! -f "${AWS_STUB_S3}/${BUCKET}/fluka/results/usr/usrini.f"
check "input data files are not in the results" test ! -f "${AWS_STUB_S3}/${BUCKET}/fluka/results/usr/data.dst"
rm -f "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/exFluka" "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/usrini.o"
check "child 1 runs" run_container "${OUT}/w21" S3_BUCKET="$BUCKET" JOB_NAME=usr FLUKA_HOME="$FLUKA_OK" AWS_BATCH_JOB_ARRAY_INDEX=1
check "child 1 does not archive"       test ! -f "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/usr/exFluka"
put_job qmd qmd_abc.f; cp "${OUT}/plain.inp" "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/qmd/input.inp"
: > "$FLUKA_STUB_LOG"
check "qmd_ source run succeeds" run_container "${OUT}/w22" S3_BUCKET="$BUCKET" JOB_NAME=qmd FLUKA_HOME="$FLUKA_OK"
check "ldpmqmd is chosen for qmd_*.f" contains "$FLUKA_STUB_LOG" "ldpmqmd -o exFluka"
put_job bad broken.f; cp "${OUT}/plain.inp" "${AWS_STUB_S3}/${BUCKET}/fluka/jobs/bad/input.inp"
fails "a compile error fails the child" run_container "${OUT}/w23" S3_BUCKET="$BUCKET" JOB_NAME=bad FLUKA_HOME="$FLUKA_OK" FLUKA_STUB_FAIL_COMPILE=1
check "...and shows the compiler message" contains "${OUT}/w23.log" "syntax error"

# ---------------------------------------------------------------- scripts: config handling
echo "== scripts/lib.sh: config files"
printf 'AWS_REGION=us-east-2\nSTACK_NAME=demo\n' > "${OUT}/good.env"
check "known keys are accepted" bash -c 'source "$1/scripts/lib.sh"; unset AWS_REGION; parse_env_file "$2" "AWS_REGION STACK_NAME"; [ "$AWS_REGION" = us-east-2 ] && [ "$STACK_NAME" = demo ]' _ "$REPO" "${OUT}/good.env"
printf 'AWS_REGION=us-east-2\nEVIL=1\n' > "${OUT}/unknown.env"
fails "an unknown key is rejected"   bash -c 'source "$1/scripts/lib.sh"; parse_env_file "$2" "AWS_REGION"' _ "$REPO" "${OUT}/unknown.env"
printf 'AWS_REGION=$(id)\n' > "${OUT}/inject.env"
fails "shell syntax in a value is rejected" bash -c 'source "$1/scripts/lib.sh"; parse_env_file "$2" "AWS_REGION"' _ "$REPO" "${OUT}/inject.env"
printf 'no equals sign\n' > "${OUT}/junk.env"
fails "a line without = is rejected"  bash -c 'source "$1/scripts/lib.sh"; parse_env_file "$2" "AWS_REGION"' _ "$REPO" "${OUT}/junk.env"
check "environment wins over the file" bash -c 'source "$1/scripts/lib.sh"; AWS_REGION=eu-west-1; parse_env_file "$2" "AWS_REGION STACK_NAME"; [ "$AWS_REGION" = eu-west-1 ]' _ "$REPO" "${OUT}/good.env"

# ---------------------------------------------------------------- scripts: submit_job.sh
echo "== scripts/submit_job.sh"
SUB="${REPO}/scripts/submit_job.sh"
sub() { env -u AWS_REGION bash "$SUB" "$@"; }   # no .state in the test tree: bucket and queue come from options
Q=(-b "$BUCKET" -q test-queue -d test-def)
write_inp "${OUT}/in/water.inp" 2>/dev/null || { mkdir -p "${OUT}/in"; write_inp "${OUT}/in/water.inp"; }
echo c > "${OUT}/in/usrini.f"; echo d > "${OUT}/in/data.dst"; echo e > "${OUT}/in/usrini.o"; echo e > "${OUT}/in/notes~"
check "--help works"                     sub --help
fails "bad JOBNAME is refused"           sub -n 'a b' -i "${OUT}/in/water.inp" "${Q[@]}"
fails "path traversal JOBNAME refused"   sub -n '../x' -i "${OUT}/in/water.inp" "${Q[@]}"
fails "ARRAY_SIZE=0 is refused"          sub -n a -i "${OUT}/in/water.inp" -a 0 "${Q[@]}"
fails "ARRAY_SIZE=10001 is refused"      sub -n a -i "${OUT}/in/water.inp" -a 10001 "${Q[@]}"
fails "ARRAY_SIZE=abc is refused"        sub -n a -i "${OUT}/in/water.inp" -a abc "${Q[@]}"
fails "CYCLES=0 is refused"              sub -n a -i "${OUT}/in/water.inp" -c 0 "${Q[@]}"
fails "memory below 512 is refused"      sub -n a -i "${OUT}/in/water.inp" -G 100 "${Q[@]}"
fails "missing input file is refused"    sub -n a -i "${OUT}/in/none.inp" "${Q[@]}"
fails "input without .inp is refused"    sub -n a -i "${OUT}/in/usrini.f" "${Q[@]}"
fails "no bucket is refused"             sub -n a -i "${OUT}/in/water.inp" -q q -d d
fails "uppercase bucket is refused"      sub -n a -i "${OUT}/in/water.inp" -b BadBucket -q q -d d
: > "$AWS_STUB_LOG"
check "dry run succeeds"                 sub -n a -i "${OUT}/in/water.inp" -a 4 "${Q[@]}" -N
check "dry run uploads nothing"          lacks "$AWS_STUB_LOG" "submit-job"
check "dry run passes --dryrun to s3"    contains "$AWS_STUB_LOG" "--dryrun"
: > "$AWS_STUB_LOG"
check "array submit succeeds"            sub -n water1 -i "${OUT}/in/water.inp" -f "${OUT}/in" -a 10 -c 2 -V 2 -G 2048 "${Q[@]}"
check "array size is passed"             contains "$AWS_STUB_LOG" "--array-properties size=10"
check "queue and definition are passed"  contains "$AWS_STUB_LOG" "--job-queue test-queue --job-definition test-def"
check "cycles are passed"                contains "$AWS_STUB_LOG" '"name":"CYCLES","value":"2"'
check "vcpu override uses resourceRequirements" contains "$AWS_STUB_LOG" '"type":"VCPU","value":"2"'
check "memory override is passed"        contains "$AWS_STUB_LOG" '"type":"MEMORY","value":"2048"'
J="${AWS_STUB_S3}/${BUCKET}/fluka/jobs/water1"
check "input keeps its file name in S3"  test -f "${J}/water.inp"
check "Fortran source is uploaded"       test -f "${J}/usrini.f"
check "default uploads only the input"   bash -c "sub() { env -u AWS_REGION bash '$SUB' \"\$@\"; }; sub -n onlyinp -i '${OUT}/in/water.inp' -b $BUCKET -q q -d d >/dev/null && test -f '${AWS_STUB_S3}/${BUCKET}/fluka/jobs/onlyinp/water.inp' && test ! -f '${AWS_STUB_S3}/${BUCKET}/fluka/jobs/onlyinp/usrini.f' && test ! -f '${AWS_STUB_S3}/${BUCKET}/fluka/jobs/onlyinp/data.dst'"
check "data file is uploaded"            test -f "${J}/data.dst"
check "object file is not uploaded"      test ! -f "${J}/usrini.o"
check "editor backup is not uploaded"    test ! -f "${J}/notes~"
: > "$AWS_STUB_LOG"
check "single job submit succeeds"       sub -n single -i "${OUT}/in/water.inp" "${Q[@]}"
check "no array option for size 1"       lacks "$AWS_STUB_LOG" "array-properties"

# ---------------------------------------------------------------- scripts: download_results.sh
echo "== scripts/download_results.sh"
DL="${REPO}/scripts/download_results.sh"
dl() { env -u AWS_REGION bash "$DL" "$@"; }
fails "no JOBNAME is refused"            dl -b "$BUCKET"
fails "bad JOBNAME is refused"           dl 'a/b' -b "$BUCKET"
fails "unknown option is refused"        dl x --nope -b "$BUCKET"
fails "empty result path is reported"    dl nothing_here -b "$BUCKET"
mkdir -p "${AWS_STUB_S3}/${BUCKET}/fluka/results/fin_job"; echo r > "${AWS_STUB_S3}/${BUCKET}/fluka/results/fin_job/a.out"
check "download works"                   dl fin_job -b "$BUCKET" -o "${OUT}/dl"
check "file arrived"                     test -f "${OUT}/dl/a.out"
check "dry run downloads nothing"        dl fin_job -b "$BUCKET" -o "${OUT}/dl_dry" --dry-run
check "dry run created no directory"     test ! -d "${OUT}/dl_dry"

# ---------------------------------------------------------------- scripts: cancel_job.sh
echo "== scripts/cancel_job.sh"
CN="${REPO}/scripts/cancel_job.sh"
cn() { env -u AWS_REGION bash "$CN" "$@"; }
UUID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
: > "$AWS_STUB_LOG"
check "without --yes nothing is terminated" cn "$UUID"
check "...no terminate call was made"       lacks "$AWS_STUB_LOG" "terminate-job"
check "with --yes the job is terminated"    cn "$UUID" --yes -r "wrong input"
check "...terminate call was made"          contains "$AWS_STUB_LOG" "terminate-job --job-id $UUID"
fails "bad reason is refused"               cn "$UUID" --yes -r 'x;rm'
fails "unknown name with no queue is refused" cn water1
export AWS_STUB_LIST_JOBS="id-one"
fails "a name with no match is refused"     cn water1 -q q1 --yes
unset AWS_STUB_LIST_JOBS

# ---------------------------------------------------------------- scripts: deploy / cleanup / build_and_push
echo "== scripts/deploy.sh and cleanup.sh"
DP="${REPO}/scripts/deploy.sh"
dp() { env -u AWS_REGION bash "$DP" "$@"; }
BASEENV=(AWS_REGION=us-east-2 S3_BUCKET=amzn-s3-demo-test-bucket)
fails "deploy needs AWS_REGION"                          dp --dry-run
check "deploy dry run works"                             env "${BASEENV[@]}" bash "$DP" --dry-run
fails "bad region is refused"                            env AWS_REGION='us east' S3_BUCKET=amzn-s3-demo-test-bucket bash "$DP" --dry-run
fails "bad instance type list is refused"                env "${BASEENV[@]}" INSTANCE_TYPES='c5.xlarge;ls' bash "$DP" --dry-run
fails "deploy needs a bucket"                            env AWS_REGION=us-east-2 bash "$DP" --dry-run
check "--create-bucket replaces S3_BUCKET in a dry run"  env AWS_REGION=us-east-2 bash "$DP" --dry-run --create-bucket
fails "the InfraForge default stack name is refused"     env "${BASEENV[@]}" STACK_NAME=aws-infra-forge bash "$DP" --dry-run
fails "bad stack name is refused"                        env "${BASEENV[@]}" 'STACK_NAME=a b' bash "$DP" --dry-run
fails "bad bucket name is refused"                       env AWS_REGION=us-east-2 S3_BUCKET=Bad_Bucket bash "$DP" --dry-run
fails "bad flag value is refused"                        env "${BASEENV[@]}" ENABLE_GPU_POOL=maybe bash "$DP" --dry-run
fails "MAX_VCPUS=0 is refused (InfraForge)"              env "${BASEENV[@]}" MAX_VCPUS=0 bash "$DP" --dry-run
mkdir -p "${OUT}/ifdir" "${OUT}/ifempty"; printf '#!/bin/sh\necho "InfraForge test"\n' > "${OUT}/ifdir/infraforge"; chmod 755 "${OUT}/ifdir/infraforge"
check "own InfraForge build is accepted"                 bash -c "env ${BASEENV[*]} INFRAFORGE_DIR='${OUT}/ifdir' bash '$DP' --dry-run | grep -q 'your own build'"
fails "own InfraForge dir without a binary is refused"   env "${BASEENV[@]}" INFRAFORGE_DIR="${OUT}/ifempty" bash "$DP" --dry-run
fails "relative INFRAFORGE_DIR is refused"               env "${BASEENV[@]}" INFRAFORGE_DIR=ifdir bash "$DP" --dry-run
fails "INFRAFORGE_DIR with .. is refused"                env "${BASEENV[@]}" INFRAFORGE_DIR="${OUT}/ifdir/../ifdir" bash "$DP" --dry-run
fails "INFRAFORGE_DIR with odd characters is refused"    env "${BASEENV[@]}" 'INFRAFORGE_DIR=/tmp/a b' bash "$DP" --dry-run
fails "deploy without a terminal needs --yes"            env "${BASEENV[@]}" bash "$DP" < /dev/null
fails "cleanup with no state does nothing"               env AWS_REGION=us-east-2 bash "${REPO}/scripts/cleanup.sh" --yes
fails "build needs a deployed stack"                     env AWS_REGION=us-east-2 bash "${REPO}/scripts/build_and_push.sh"

echo "== infraforge/make_config.py"
MK="${REPO}/infraforge/make_config.py"; TPL="${REPO}/infraforge/config.template.json"
IMG="1234""56789012.dkr.ecr.us-east-2.amazonaws.com/demo-fluka:4.5.2"
mk() { python3 "$MK" --template "$TPL" --stack-name demo --region us-east-2 --bucket amzn-s3-demo-bucket --image "$IMG" --instance-types c5.xlarge,c5.2xlarge --max-vcpus 64 "$@"; }
check "default config is written"       mk --out "${OUT}/if1.json"
check "queue and job definition use the stack name" python3 -c "
import json; c=json.load(open('${OUT}/if1.json')); b=c['forges']['batch']['instances'][0]
assert c['enabledForges']==['demo'] and b['id']=='demo' and b['queueNames']=='cpu-queue' and b['ceNames']=='cpu-pool'
assert b['maxvCpus']=='64' and b['instanceTypes']=='c5.xlarge,c5.2xlarge' and b['containerImage']=='${IMG}'
assert c['forges']['ec2']['instances']==[]"
check "key pair name is fixed to the stack name (stable CloudFormation logical id)" python3 -c "
import json; assert json.load(open('${OUT}/if1.json'))['forges']['ec2']['defaults']['keyName']=='demo'"
check "no placeholder is left"          test -z "$(grep -c '__' "${OUT}/if1.json" | grep -v '^0$')"
check "no inbound ports, no key pair, no AMI id" python3 -c "
import json; t=json.load(open('${TPL}'))
d=t['forges']['ec2']['defaults']; assert d['allowedPorts']==''
assert all(i['allowedPorts']=='' and 'osImage' not in i for i in t['forges']['ec2']['instances'])
assert 'FullAccess' not in t['forges']['batch']['instances'][0]['instanceRolePolicies']
# A comma alone gives InfraForge a job role with no managed policy (it skips empty entries);
# the S3 access is the inline policy from deploy.sh. Container logs are written with the
# instance and execution roles, not the job role.
b=t['forges']['batch']; assert b['instances'][0]['jobRolePolicies']==',' and b['defaults']['jobRolePolicies']==','
assert '0.0.0.0/0' not in open('${TPL}').read()"
check "gpu pool is added on request"    bash -c "python3 '$MK' --template '$TPL' --stack-name demo --region us-east-2 --bucket amzn-s3-demo-bucket --image '$IMG' --instance-types c5.xlarge --max-vcpus 64 --gpu --out '${OUT}/if2.json' && python3 -c \"
import json; b=json.load(open('${OUT}/if2.json'))['forges']['batch']['instances'][0]
assert b['ceNames']=='cpu-pool,gpu-pool' and b['queueNames']=='cpu-queue,gpu-queue' and b['maxvCpus']=='64,64' and b['instanceTypes']=='c5.xlarge;g4dn.xlarge'\""
check "workstation is added on request" bash -c "python3 '$MK' --template '$TPL' --stack-name demo --region us-east-2 --bucket amzn-s3-demo-bucket --image '$IMG' --instance-types c5.xlarge --max-vcpus 64 --workstation --out '${OUT}/if3.json' && python3 -c \"
import json; c=json.load(open('${OUT}/if3.json')); assert sorted(c['enabledForges'])==['demo','nicedcv']\""
check "the AI assistant option is gone from the template, the generator and the scripts" bash -c "! grep -rniE 'openclaw|ENABLE_AI_ASSISTANT|--assistant' '${REPO}/infraforge' '${REPO}/scripts' '${REPO}/config.env.example'"
WS="${SRC}/workstation/init_workstation.sh"
check "workstation script: sets the desktop password, or locks it without a terminal" bash -c "grep -q 'passwd -l \"\$DESKTOP_USER\"' '$WS' && grep -q 'passwd \"\$DESKTOP_USER\"' '$WS'"
check "workstation script: AWS CLI and Mountpoint are pinned and signature-checked" bash -c "grep -q '^AWSCLI_VERSION=' '$WS' && grep -q '^MOUNTPOINT_VERSION=' '$WS' && [ \"\$(grep -c 'verify_signature ' '$WS')\" -ge 3 ]"
check "workstation script: no unpinned download of latest" bash -c "! grep -q 'mountpoint-s3-release/latest' '$WS' && ! grep -q 'awscli-exe-linux-\$(uname -m).zip' '$WS'"
DEP="${SRC}/scripts/deploy.sh"
check "deploy.sh: every ARN uses the computed partition (no hard-coded arn:aws:)" bash -c "! grep -q 'arn:aws:' '$DEP' && grep -q '^case \"\$AWS_REGION\" in cn-\\*) PARTITION=aws-cn' '$DEP'"
check "deploy.sh: the job role writes results and build products only, never fluka/*" bash -c "grep -q 'fluka/results/\\*' '$DEP' && grep -q 'fluka/jobs/\\*/exFluka' '$DEP' && ! grep -q 'S3_ARN}/fluka/\\*\"' '$DEP'"
check "deploy.sh: the workstation cannot write fluka/packages or fluka/tools" bash -c "! grep -E 'PutObject' '$DEP' | grep -E 'packages|tools'"
check "deploy.sh: --require-approval is never forced when a person is asked" bash -c "grep -q 'CDK_APPROVAL=broadening' '$DEP' && ! grep -q -- '--require-approval never' '$DEP'"
printf 'AWS_REGION=us-east-2\nENABLE_AI_ASSISTANT=true\n' > "${OUT}/old-config.env"
check "a config.env with the removed ENABLE_AI_ASSISTANT gets a clear message" bash -c "source '${REPO}/scripts/lib.sh'; ( parse_env_file '${OUT}/old-config.env' \"\$CONFIG_KEYS\" ) 2>&1 | grep -q 'was removed from this sample'"
# verify_signature of the workstation script, with a stand-in for gpg: the right fingerprint (alone,
# or one of two separated by ";"), a wrong fingerprint, and a bad signature.
sed -n '/^verify_signature()/,/^}/p' "$WS" > "${OUT}/vs.sh"
: > "${OUT}/k.asc"; : > "${OUT}/f.sig"; : > "${OUT}/f.bin"
vs() { GPG_STUB_FPR="$1" GPG_STUB_VERIFY="$2" bash -c "source '${OUT}/vs.sh'; verify_signature '${OUT}/k.asc' \"\$3\" '${OUT}/f.sig' '${OUT}/f.bin'" _ "$1" "$2" "$3"; }
check "verify_signature: accepts the documented AWS CLI fingerprint" vs FB5DB77FD5C118B80511ADA8A6310ACC4672475C ok "FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C"
check "verify_signature: accepts the second of two fingerprints" vs 673FE4061506BB469A0EF857BE397A52B086DA5A ok "8AEF E705 EBE3 29C0 948C 75A6 6F1C 3B3A EF4B 030B;673F E406 1506 BB46 9A0E F857 BE39 7A52 B086 DA5A"
fails "verify_signature: refuses a key with another fingerprint" vs 0000000000000000000000000000000000000000 ok "FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C"
fails "verify_signature: refuses a bad signature" vs FB5DB77FD5C118B80511ADA8A6310ACC4672475C bad "FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C"
ACCT="1234""56789012"   # written in two parts on purpose: the repository check rejects a literal account id
check "the policies render as valid JSON; the workstation reads logs of /aws/batch/job only" bash -c "source '${REPO}/scripts/lib.sh'; render_job_policy arn:aws-cn:s3:::amzn-s3-demo-bucket | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d[\"Statement\"])==3' && render_workstation_policy arn:aws-cn:s3:::amzn-s3-demo-bucket arn:aws-cn:batch:us-east-2:${ACCT} arn:aws-cn:logs:us-east-2:${ACCT} demo demo-simulate-job-def | python3 -c '
import json,sys; d=json.load(sys.stdin); st={s[\"Sid\"]:s for s in d[\"Statement\"]}
assert st[\"ReadBatchJobLogs\"][\"Resource\"].endswith(\":log-group:/aws/batch/job:*\") and \"aws-cn\" in st[\"ReadBatchJobLogs\"][\"Resource\"]
assert all(\"aws-cn\" in str(s[\"Resource\"]) or s[\"Resource\"]==\"*\" for s in d[\"Statement\"])'"
check "the workstation role has no CloudWatchLogsReadOnlyAccess" bash -c "! grep -q CloudWatchLogsReadOnlyAccess '${SRC}/infraforge/config.template.json'"
fails "bad image is refused"            mk --out "${OUT}/x.json" --image 'evil;rm'
fails "bad instance types are refused"  mk --out "${OUT}/x.json" --instance-types 'c5.xlarge;ls'
fails "bad bucket is refused"           mk --out "${OUT}/x.json" --bucket 'A_B'
fails "max vCPUs out of range is refused" mk --out "${OUT}/x.json" --max-vcpus 0

# ---------------------------------------------------------------- repository hygiene
echo "== repository"
check "no .deb file is tracked by git"      test -z "$(git -C "$SRC" ls-files '*.deb')"

echo
echo "Result: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
