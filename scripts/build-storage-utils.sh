#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Deterministically builds static-pie musl storage utilities for the immutable rootfs
# (losetup, veritysetup, blkdiscard, ibitus-dm-crypt; fike/ibitus-os#149).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=0
OUT_DIR="${REPO_ROOT}/out/storage-utils"
SRC_DIR="${REPO_ROOT}/tools/storage-utils"
TOOLS=(losetup veritysetup blkdiscard ibitus-dm-crypt ibitus-partprobe)

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--out-dir DIR]

Builds reproducible zero-dependency static-pie musl binaries for:
  losetup, veritysetup, blkdiscard, ibitus-dm-crypt, ibitus-partprobe
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --out-dir)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "ERROR: --out-dir requires a non-empty path" >&2
                exit 2
            fi
            OUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown option '$1'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if ! ibitus_validate_safe_dir "--out-dir" "${OUT_DIR}" "${REPO_ROOT}" --allow-tmp; then
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would compile ${TOOLS[*]} from ${SRC_DIR} with musl-gcc -static -pie -Os -> ${OUT_DIR}"
    exit 0
fi

for req in musl-gcc file readelf; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

mkdir -p "${OUT_DIR}"
for tool in "${TOOLS[@]}"; do
    src="${SRC_DIR}/${tool}.c"
    out="${OUT_DIR}/${tool}"
    if [ ! -f "${src}" ]; then
        echo "ERROR: missing source file '${src}'" >&2
        exit 1
    fi
    musl-gcc \
        -std=c11 \
        -Os \
        -static \
        -pie \
        -fPIE \
        -fstack-protector-strong \
        -D_FORTIFY_SOURCE=2 \
        -Wall \
        -Wextra \
        -Werror \
        "-ffile-prefix-map=${REPO_ROOT}=." \
        -Wl,--build-id=none \
        -o "${out}" \
        "${src}"
    chmod 0755 "${out}"
    info_line="$(file -b "${out}")"
    if [[ "${info_line}" != *"static"* ]]; then
        echo "ERROR: expected static ELF for ${out}, got: ${info_line}" >&2
        exit 1
    fi
    needed="$(readelf -d "${out}" 2>/dev/null | grep '(NEEDED)' || true)"
    if [ -n "${needed}" ]; then
        echo "ERROR: unexpected dynamic NEEDED entries in ${out}: ${needed}" >&2
        exit 1
    fi
    echo "  built static-pie: ${tool} -> ${info_line}"
done

echo "PASS: built all ${#TOOLS[@]} static-pie musl storage utilities into ${OUT_DIR}"
