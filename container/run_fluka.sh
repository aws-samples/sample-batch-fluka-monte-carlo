#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Container entry point: one AWS Batch array child runs one FLUKA simulation.
#
# Usage:  run_fluka.sh simulate
#   download the input from S3 -> compile and link user routines (optional)
#   -> set the random seed -> rfluka -> upload the results to S3
#
# Environment variables (set by scripts/submit_job.sh through the job definition):
#   S3_BUCKET         required; bucket with the input and the results
#   JOB_NAME          job name used in the S3 paths                  (default: fluka)
#   CYCLES            rfluka -M value                                (default: 5)
#   INPUT_FILENAME    name of the FLUKA input file, ends in .inp     (default: input.inp)
#   S3_INPUT_PREFIX   input prefix in the bucket                     (default: fluka/jobs)
#   S3_OUTPUT_PREFIX  result prefix in the bucket                    (default: fluka/results)
#   FLUKA_HOME        FLUKA installation directory                   (default: /usr/local/fluka)
# Set by AWS Batch for array jobs:
#   AWS_BATCH_JOB_ARRAY_INDEX   child number, starting at 0; the random seed is index + 1
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

# ---- phase argument: only "simulate" exists
PHASE="${1:-simulate}"
[[ "${PHASE}" == "simulate" ]] || die "unsupported phase '${PHASE}'; only 'simulate' is supported"

# ---- environment and validation (every value ends up in a path or a command)
JOB_NAME="${JOB_NAME:-fluka}"
CYCLES="${CYCLES:-5}"
S3_BUCKET="${S3_BUCKET:-}"
S3_INPUT_PREFIX="${S3_INPUT_PREFIX:-fluka/jobs}"
S3_OUTPUT_PREFIX="${S3_OUTPUT_PREFIX:-fluka/results}"
INPUT_FILENAME="${INPUT_FILENAME:-input.inp}"
INDEX="${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
FLUKA_HOME="${FLUKA_HOME:-/usr/local/fluka}"

[[ -n "${S3_BUCKET}" ]] || die "S3_BUCKET is not set"
[[ "${S3_BUCKET}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "invalid S3_BUCKET"
[[ "${JOB_NAME}" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || die "invalid JOB_NAME"
[[ "${CYCLES}" =~ ^[0-9]{1,4}$ && $((10#${CYCLES})) -ge 1 ]] || die "invalid CYCLES"
[[ "${INDEX}" =~ ^[0-9]{1,5}$ ]] || die "invalid AWS_BATCH_JOB_ARRAY_INDEX"
[[ "${INPUT_FILENAME}" =~ ^[A-Za-z0-9._-]+\.inp$ ]] || die "INPUT_FILENAME must end in .inp and contain only letters, digits, . _ -"
for prefix in "${S3_INPUT_PREFIX}" "${S3_OUTPUT_PREFIX}"; do
    [[ "${prefix}" =~ ^[A-Za-z0-9_./-]+$ && "${prefix}" != *..* ]] || die "invalid S3 prefix '${prefix}'"
done

SEED=$((10#${INDEX} + 1))
INPUT_BASENAME="${INPUT_FILENAME%.inp}"
FLUKA_BIN="${FLUKA_HOME}/bin"
FLUKA_DATA="${FLUKA_HOME}/data"
S3_INPUT_PATH="s3://${S3_BUCKET}/${S3_INPUT_PREFIX}/${JOB_NAME}/"
S3_OUTPUT_PATH="s3://${S3_BUCKET}/${S3_OUTPUT_PREFIX}/${JOB_NAME}/"

echo "======================================================"
echo "  FLUKA simulate"
echo "  JOB_NAME : ${JOB_NAME}  INDEX: ${INDEX}  SEED: ${SEED}"
echo "  INPUT    : ${INPUT_FILENAME}"
echo "  CYCLES   : ${CYCLES}"
echo "  FROM     : ${S3_INPUT_PATH}"
echo "  TO       : ${S3_OUTPUT_PATH}"
echo "======================================================"

# ---- check the FLUKA installation first, and report everything that is missing at once
MISSING=()
for tool in rfluka fff lfluka ldpmqmd; do
    [[ -x "${FLUKA_BIN}/${tool}" ]] || MISSING+=("${FLUKA_BIN}/${tool}")
done
if [[ ! -d "${FLUKA_DATA}" ]]; then
    MISSING+=("${FLUKA_DATA}/ (directory missing)")
elif [[ -z "$(ls -A "${FLUKA_DATA}" 2>/dev/null)" ]]; then
    MISSING+=("${FLUKA_DATA}/ (directory empty)")
fi
if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "ERROR: the FLUKA installation is incomplete; missing or not executable:" >&2
    printf '  - %s\n' "${MISSING[@]}" >&2
    exit 1
fi
echo "OK: FLUKA installation found"

# ---- download the input (the input file, *.f sources, run-time data files)
# Editor backups and object files are skipped: objects are always rebuilt here.
echo ">> downloading ${S3_INPUT_PATH}"
aws s3 cp "${S3_INPUT_PATH}" . --recursive --no-progress --exclude "*~" --exclude "*.o"
[[ -f "./${INPUT_FILENAME}" ]] || die "input file ${INPUT_FILENAME} was not found under ${S3_INPUT_PATH}"
echo "OK: download finished"

# Remember the input files that came from S3 (data files, for example): they are not results.
INPUT_FILES=()
for f in ./*; do
    name="${f#./}"
    if [[ -f "${f}" && "${name}" =~ ^[A-Za-z0-9._-]+$ ]]; then INPUT_FILES+=("${name}"); fi
done

# ---- compile and link user routines (only when *.f files are present)
shopt -s nullglob
SOURCES=(*.f)
QMD_SOURCES=(qmd_*.f)
shopt -u nullglob

HAS_FORTRAN=false
if [[ ${#SOURCES[@]} -gt 0 ]]; then
    HAS_FORTRAN=true
    echo ">> compiling ${#SOURCES[@]} Fortran source file(s)"
    for src in "${SOURCES[@]}"; do
        echo "   compile: ${src}"
        COMPILE_ERR="$(mktemp)"
        if ! "${FLUKA_BIN}/fff" "${src}" 2>"${COMPILE_ERR}"; then
            echo "ERROR: Fortran compile failed for ${src}" >&2
            echo "fff stderr:" >&2
            cat "${COMPILE_ERR}" >&2
            rm -f "${COMPILE_ERR}"
            exit 1
        fi
        rm -f "${COMPILE_ERR}"
    done
    echo "OK: all sources compiled"

    # qmd_*.f files need the linker that includes the QMD code; otherwise use the standard one
    LINKER="lfluka"
    if [[ ${#QMD_SOURCES[@]} -gt 0 ]]; then
        LINKER="ldpmqmd"
    fi

    echo ">> linking with ${LINKER}"
    LINK_ERR="$(mktemp)"
    if ! "${FLUKA_BIN}/${LINKER}" -o exFluka ./*.o 2>"${LINK_ERR}"; then
        echo "ERROR: link failed with ${LINKER}" >&2
        echo "${LINKER} stderr:" >&2
        cat "${LINK_ERR}" >&2
        rm -f "${LINK_ERR}"
        exit 1
    fi
    rm -f "${LINK_ERR}"
    echo "OK: linked exFluka"

    # child 0 keeps the build products next to the input, so a run can be traced back to them
    if [[ "${INDEX}" == "0" ]]; then
        echo ">> child 0: archiving exFluka and object files"
        aws s3 cp ./exFluka "${S3_INPUT_PATH}exFluka" --no-progress
        for obj in ./*.o; do
            aws s3 cp "${obj}" "${S3_INPUT_PATH}$(basename "${obj}")" --no-progress
        done
        echo "OK: archived to ${S3_INPUT_PATH}"
    fi
fi

# ---- random seed: copy the input to <name>_<seed>.inp and set the RANDOMIZ card
# RANDOMIZ uses fixed-width fields: WHAT(1) = 1.0, WHAT(2) = seed.
SEEDED_INPUT="${INPUT_BASENAME}_${SEED}.inp"
echo ">> preparing ${SEEDED_INPUT}"
cp "./${INPUT_FILENAME}" "./${SEEDED_INPUT}"

RANDOMIZ_LINE="$(printf 'RANDOMIZ%10s%10s' '1.0' "${SEED}.0")"
if grep -q '^RANDOMIZ' "./${SEEDED_INPUT}"; then
    sed "s/^RANDOMIZ.*/${RANDOMIZ_LINE}/" "./${SEEDED_INPUT}" > "./${SEEDED_INPUT}.tmp"
    mv "./${SEEDED_INPUT}.tmp" "./${SEEDED_INPUT}"
else
    echo "${RANDOMIZ_LINE}" >> "./${SEEDED_INPUT}"
fi
echo "OK: RANDOMIZ card set (seed ${SEED})"

# ---- run FLUKA
echo ">> running FLUKA (cycles: ${CYCLES})"
if [[ "${HAS_FORTRAN}" == "true" ]]; then
    "${FLUKA_BIN}/rfluka" -e ./exFluka -M "${CYCLES}" "${INPUT_BASENAME}_${SEED}"
else
    "${FLUKA_BIN}/rfluka" -M "${CYCLES}" "${INPUT_BASENAME}_${SEED}"
fi
echo "OK: simulation finished"

# ---- upload the results
# Not uploaded: the files that were downloaded as input, sources, objects, the executable and
# FLUKA's run-time random files (ran*).
UPLOAD_EXCLUDES=(--exclude "*.inp" --exclude "*.f" --exclude "*.o" --exclude "exFluka" --exclude "ran*")
for name in "${INPUT_FILES[@]+"${INPUT_FILES[@]}"}"; do
    UPLOAD_EXCLUDES+=(--exclude "${name}")
done
echo ">> uploading results to ${S3_OUTPUT_PATH}"
aws s3 cp . "${S3_OUTPUT_PATH}" --recursive --no-progress "${UPLOAD_EXCLUDES[@]}"

echo "======================================================"
echo "  Done. Results: ${S3_OUTPUT_PATH}"
echo "======================================================"
