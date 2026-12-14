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
OUT_KERNEL="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DRY_RUN=0
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--force] [--out PATH]

Downloads (with SHA-256 verification against kernel.org sha256sums.asc), configures,
and compiles Linux ${KERNEL_VERSION} LTS with the IbitusOS KSPP fragment.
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

TARBALL_PATH="${CACHE_DIR}/${TARBALL_NAME}"
SUMS_PATH="${CACHE_DIR}/sha256sums-${KERNEL_MAJOR}.x.asc"
SRC_DIR="${CACHE_DIR}/linux-${KERNEL_VERSION}"
BUILD_DIR="${CACHE_DIR}/build-linux-${KERNEL_VERSION}"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would verify ${TARBALL_NAME} against ${SHA256SUMS_URL} in ${CACHE_DIR}"
    echo "[dry-run] Would merge x86_64_defconfig + ${KSPP_CONFIG} and verify hardened Kconfig options"
    echo "[dry-run] Would build bzImage -> ${OUT_KERNEL}"
    exit 0
fi

for req in curl tar xz sha256sum make gcc bc flex bison; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required kernel build tool '${req}'" >&2
        exit 1
    fi
done

if [ ! -f "${KSPP_CONFIG}" ]; then
    echo "ERROR: missing KSPP config fragment at ${KSPP_CONFIG}" >&2
    exit 1
fi

if [ "${FORCE}" -eq 0 ] && [ -f "${OUT_KERNEL}" ] && [ "${OUT_KERNEL}" -nt "${KSPP_CONFIG}" ]; then
    echo "Using cached kernel image: ${OUT_KERNEL}"
    exit 0
fi

mkdir -p "${CACHE_DIR}" "$(dirname "${OUT_KERNEL}")"

echo "==> Fetching kernel.org sha256sums.asc"
curl -fsSL "${SHA256SUMS_URL}" -o "${SUMS_PATH}.tmp"
mv "${SUMS_PATH}.tmp" "${SUMS_PATH}"

expected_hash="$(awk -v file="${TARBALL_NAME}" '$2 == file { print $1; exit }' "${SUMS_PATH}")"
if [ -z "${expected_hash}" ] || ! [[ "${expected_hash}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: failed to locate valid SHA-256 digest for ${TARBALL_NAME} in ${SUMS_PATH}" >&2
    exit 1
fi

if [ ! -f "${TARBALL_PATH}" ] || ! printf '%s  %s\n' "${expected_hash}" "${TARBALL_PATH}" | sha256sum -c - --status; then
    echo "==> Downloading ${KERNEL_URL}"
    curl -fsSL "${KERNEL_URL}" -o "${TARBALL_PATH}.tmp"
    mv "${TARBALL_PATH}.tmp" "${TARBALL_PATH}"
fi

echo "==> Verifying SHA-256 of ${TARBALL_NAME}"
printf '%s  %s\n' "${expected_hash}" "${TARBALL_PATH}" | sha256sum -c -

if [ ! -d "${SRC_DIR}" ]; then
    echo "==> Extracting ${TARBALL_NAME} to ${SRC_DIR}"
    tar -xJf "${TARBALL_PATH}" -C "${CACHE_DIR}"
fi

mkdir -p "${BUILD_DIR}"
echo "==> Configuring Linux ${KERNEL_VERSION} with x86_64_defconfig + ${KSPP_CONFIG}"
make -C "${SRC_DIR}" O="${BUILD_DIR}" x86_64_defconfig
"${SRC_DIR}/scripts/kconfig/merge_config.sh" -m -O "${BUILD_DIR}" "${BUILD_DIR}/.config" "${KSPP_CONFIG}"
make -C "${SRC_DIR}" O="${BUILD_DIR}" olddefconfig

required_cfg=(
    "CONFIG_EROFS_FS=y"
    "CONFIG_DM_VERITY=y"
    "CONFIG_DM_INIT=y"
    "CONFIG_CGROUP_SCHED=y"
    "CONFIG_TCG_CRB=y"
    "CONFIG_EFI_STUB=y"
    "CONFIG_VIRTIO_BLK=y"
    "CONFIG_VIRTIO_NET=y"
    "CONFIG_DEVTMPFS_MOUNT=y"
    "CONFIG_SERIAL_8250_CONSOLE=y"
    "CONFIG_IP_PNP=y"
)
for opt in "${required_cfg[@]}"; do
    if ! grep -qxF "${opt}" "${BUILD_DIR}/.config"; then
        echo "ERROR: resolved kernel .config missing required option '${opt}'" >&2
        exit 1
    fi
done

for forbidden in CONFIG_DRM CONFIG_SOUND CONFIG_SND CONFIG_BT CONFIG_CGROUP_V1; do
    if grep -qE "^${forbidden}=[ym]" "${BUILD_DIR}/.config"; then
        echo "ERROR: resolved kernel .config unexpectedly enabled forbidden option '${forbidden}'" >&2
        exit 1
    fi
done

echo "==> Compiling Linux ${KERNEL_VERSION} bzImage using $(nproc) jobs"
make -C "${SRC_DIR}" O="${BUILD_DIR}" -j"$(nproc)" bzImage

cp -f "${BUILD_DIR}/arch/x86/boot/bzImage" "${OUT_KERNEL}"
echo "Built hardened kernel image: ${OUT_KERNEL}"
