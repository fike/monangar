#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible hardened Linux 6.12 LTS KSPP kernel builder for IbitusOS PoC-1.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
KERNEL_MAJOR="${KERNEL_VERSION%%.*}"
TARBALL_NAME="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/${TARBALL_NAME}"
SHA256SUMS_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/sha256sums.asc"

CACHE_DIR="${REPO_ROOT}/cache"
KSPP_CONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp.config"
PINNED_SHA_FILE="${REPO_ROOT}/kernel/linux-6.12.sha256"
KERNEL_KEYRING="${REPO_ROOT}/kernel/keys/kernel-org-autosigner.gpg"
OUT_KERNEL="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DRY_RUN=0
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--force] [--out PATH]

Verifies kernel.org PGP signature and repo-pinned SHA-256 checksum, configures,
and deterministically compiles Linux ${KERNEL_VERSION} LTS with the IbitusOS KSPP fragment.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --out)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "ERROR: --out requires a non-empty path argument" >&2
                usage >&2
                exit 2
            fi
            OUT_KERNEL="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "${OUT_KERNEL}" in
    ""|"/"|"/bin"|"/bin/"*|"/boot"|"/boot/"*|"/dev"|"/dev/"*|"/etc"|"/etc/"*|"/lib"|"/lib/"*|"/lib64"|"/lib64/"*|"/proc"|"/proc/"*|"/root"|"/root/"*|"/sbin"|"/sbin/"*|"/sys"|"/sys/"*|"/usr"|"/usr/"*)
        echo "ERROR: refusing unsafe --out path '${OUT_KERNEL}'" >&2
        exit 2
        ;;
esac
if [ -d "${OUT_KERNEL}" ]; then
    echo "ERROR: --out path '${OUT_KERNEL}' is a directory" >&2
    exit 2
fi

TARBALL_PATH="${CACHE_DIR}/${TARBALL_NAME}"
SUMS_PATH="${CACHE_DIR}/sha256sums-${KERNEL_MAJOR}.x.asc"
SRC_DIR="${CACHE_DIR}/linux-${KERNEL_VERSION}"
BUILD_DIR="${CACHE_DIR}/build-linux-${KERNEL_VERSION}"
INPUTS_HASH_FILE="${OUT_KERNEL}.inputs.sha256"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would verify ${TARBALL_NAME} PGP (${KERNEL_KEYRING}) + pinned SHA-256 (${PINNED_SHA_FILE}) in ${CACHE_DIR}"
    echo "[dry-run] Would configure x86_64_defconfig + ${KSPP_CONFIG} and verify all post-olddefconfig Kconfig directives"
    echo "[dry-run] Would build reproducible bzImage -> ${OUT_KERNEL}"
    exit 0
fi

for req in curl tar xz sha256sum gpgv python3 make gcc bc flex bison date awk; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required kernel build tool '${req}'" >&2
        exit 1
    fi
done

for req_file in "${KSPP_CONFIG}" "${PINNED_SHA_FILE}" "${KERNEL_KEYRING}"; do
    if [ ! -s "${req_file}" ]; then
        echo "ERROR: missing required kernel input file at ${req_file}" >&2
        exit 1
    fi
done

pinned_hash="$(awk -v file="${TARBALL_NAME}" '!/^[[:space:]]*(#|$)/ && $2 == file { print $1; exit }' "${PINNED_SHA_FILE}")"
if [ -z "${pinned_hash}" ] || ! [[ "${pinned_hash}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: missing or invalid pinned SHA-256 digest for ${TARBALL_NAME} in ${PINNED_SHA_FILE}" >&2
    exit 1
fi

export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
export TZ=UTC
export LC_ALL=C
export KBUILD_BUILD_TIMESTAMP
KBUILD_BUILD_TIMESTAMP="$(date -u -d "@${SOURCE_DATE_EPOCH}" '+%a %b %d %T UTC %Y')"
export KBUILD_BUILD_USER="ibitus"
export KBUILD_BUILD_HOST="monangar"
export KBUILD_BUILD_VERSION="1"

kspp_sha="$(sha256sum "${KSPP_CONFIG}" | awk '{print $1}')"
gcc_ver="$(gcc --version | head -n 1)"
inputs_digest="$(
    printf 'version=%s\nepoch=%s\ntarball=%s\nkspp=%s\ngcc=%s\n' \
        "${KERNEL_VERSION}" "${SOURCE_DATE_EPOCH}" "${pinned_hash}" "${kspp_sha}" "${gcc_ver}" \
        | sha256sum | awk '{print $1}'
)"

if [ "${FORCE}" -eq 0 ] && [ -s "${OUT_KERNEL}" ] && [ -s "${INPUTS_HASH_FILE}" ] && [ "$(cat "${INPUTS_HASH_FILE}")" = "${inputs_digest}" ]; then
    echo "Using cached kernel image (inputs hash verified): ${OUT_KERNEL}"
    exit 0
fi

mkdir -p "${CACHE_DIR}" "$(dirname "${OUT_KERNEL}")"

use_cached_sums=0
if [ "${FORCE}" -eq 0 ] && [ -s "${SUMS_PATH}" ]; then
    if gpgv --keyring "${KERNEL_KEYRING}" "${SUMS_PATH}" >/dev/null 2>&1; then
        cached_sums_hash="$(awk -v file="${TARBALL_NAME}" '$2 == file { print $1; exit }' "${SUMS_PATH}")"
        if [ "${cached_sums_hash}" = "${pinned_hash}" ]; then
            use_cached_sums=1
        fi
    fi
fi

if [ "${use_cached_sums}" -eq 0 ]; then
    echo "==> Fetching kernel.org sha256sums.asc"
    curl -fsSL "${SHA256SUMS_URL}" -o "${SUMS_PATH}.tmp"
    if ! gpgv --keyring "${KERNEL_KEYRING}" "${SUMS_PATH}.tmp"; then
        rm -f "${SUMS_PATH}.tmp"
        echo "ERROR: PGP signature verification failed for ${SHA256SUMS_URL}" >&2
        exit 1
    fi
    mv "${SUMS_PATH}.tmp" "${SUMS_PATH}"
fi

sums_hash="$(awk -v file="${TARBALL_NAME}" '$2 == file { print $1; exit }' "${SUMS_PATH}")"
if [ -z "${sums_hash}" ] || [ "${sums_hash}" != "${pinned_hash}" ]; then
    echo "ERROR: sha256sums.asc digest '${sums_hash:-none}' != pinned SHA-256 '${pinned_hash}' for ${TARBALL_NAME}" >&2
    exit 1
fi
echo "==> Verified kernel.org PGP signature and pinned SHA-256 (${pinned_hash})"

if [ ! -f "${TARBALL_PATH}" ] || ! printf '%s  %s\n' "${pinned_hash}" "${TARBALL_PATH}" | sha256sum -c - --status; then
    echo "==> Downloading ${KERNEL_URL}"
    curl -fsSL "${KERNEL_URL}" -o "${TARBALL_PATH}.tmp"
    mv "${TARBALL_PATH}.tmp" "${TARBALL_PATH}"
fi

echo "==> Verifying SHA-256 of ${TARBALL_NAME}"
printf '%s  %s\n' "${pinned_hash}" "${TARBALL_PATH}" | sha256sum -c -

if [ ! -d "${SRC_DIR}" ]; then
    echo "==> Extracting ${TARBALL_NAME} to ${SRC_DIR}"
    tar -xJf "${TARBALL_PATH}" -C "${CACHE_DIR}"
fi

case "${BUILD_DIR}" in
    "${CACHE_DIR}/build-linux-"*) ;;
    *)
        echo "ERROR: refusing unexpected BUILD_DIR '${BUILD_DIR}'" >&2
        exit 1
        ;;
esac
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

echo "==> Configuring Linux ${KERNEL_VERSION} with x86_64_defconfig + ${KSPP_CONFIG}"
make -C "${SRC_DIR}" O="${BUILD_DIR}" x86_64_defconfig
"${SRC_DIR}/scripts/kconfig/merge_config.sh" -m -O "${BUILD_DIR}" "${BUILD_DIR}/.config" "${KSPP_CONFIG}"
make -C "${SRC_DIR}" O="${BUILD_DIR}" olddefconfig

python3 - "${KSPP_CONFIG}" "${BUILD_DIR}/.config" <<'PY'
import re
import sys

frag_path, cfg_path = sys.argv[1:3]
with open(cfg_path, "r", encoding="utf-8") as fh:
    resolved_lines = set(fh.read().splitlines())

resolved_map = {}
for line in resolved_lines:
    if line.startswith("# ") and line.endswith(" is not set"):
        sym = line[2:-11]
        resolved_map[sym] = "n"
    elif line.startswith("CONFIG_") and "=" in line:
        sym, val = line.split("=", 1)
        resolved_map[sym] = val

errors = []
set_re = re.compile(r"^(CONFIG_[A-Z0-9_]+)=(.+)$")
unset_re = re.compile(r"^# (CONFIG_[A-Z0-9_]+) is not set$")

with open(frag_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line:
            continue
        m_unset = unset_re.match(line)
        if m_unset:
            sym = m_unset.group(1)
            cur = resolved_map.get(sym)
            if cur in ("y", "m"):
                errors.append(f"{sym}: expected disabled, got '{sym}={cur}'")
            elif line not in resolved_lines:
                errors.append(f"{sym}: '# {sym} is not set' was dropped or hidden by Kconfig dependencies")
            continue
        if line.startswith("#"):
            continue
        m_set = set_re.match(line)
        if not m_set:
            errors.append(f"unrecognized Kconfig directive in fragment: {line!r}")
            continue
        sym, expected = m_set.group(1), m_set.group(2)
        if line not in resolved_lines:
            cur = resolved_map.get(sym, "<absent>")
            errors.append(f"{sym}: expected '{line}', resolved '{cur}'")

if errors:
    print("ERROR: post-olddefconfig Kconfig verification failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    raise SystemExit(1)

for implied_off in ("CONFIG_SND", "CONFIG_SUNRPC", "CONFIG_SUNRPC_DEBUG"):
    if resolved_map.get(implied_off) in ("y", "m"):
        print(f"ERROR: forbidden legacy option '{implied_off}={resolved_map[implied_off]}' enabled", file=sys.stderr)
        raise SystemExit(1)

print("PASS: all KSPP kernel config directives survived olddefconfig verbatim.")
PY

if [ -e "${BUILD_DIR}/certs/signing_key.pem" ]; then
    echo "ERROR: unexpected ephemeral module signing key found in ${BUILD_DIR}/certs/signing_key.pem" >&2
    exit 1
fi

echo "==> Compiling Linux ${KERNEL_VERSION} bzImage using $(nproc) jobs"
make -C "${SRC_DIR}" O="${BUILD_DIR}" -j"$(nproc)" bzImage

cp -f "${BUILD_DIR}/arch/x86/boot/bzImage" "${OUT_KERNEL}"
printf '%s\n' "${inputs_digest}" > "${INPUTS_HASH_FILE}"
echo "Built hardened kernel image: ${OUT_KERNEL}"
