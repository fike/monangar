#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KCONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp.config"
CMDLINE="${REPO_ROOT}/kernel/cmdline.txt"
SFDISK="${REPO_ROOT}/image/partitions-ab.sfdisk"
MANIFEST="${REPO_ROOT}/image/rootfs-manifest.toml"

failures=0

require_line() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    if ! grep -Fq -- "${pattern}" "${file}"; then
        echo "FAIL [${desc}]: missing '${pattern}' in ${file}" >&2
        failures=$((failures + 1))
    fi
}

forbid_line() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    if grep -Fq -- "${pattern}" "${file}"; then
        echo "FAIL [${desc}]: forbidden pattern '${pattern}' present in ${file}" >&2
        failures=$((failures + 1))
    fi
}

echo "==> Verifying KSPP kernel fragment (${KCONFIG})"
required_kconfig=(
    "CONFIG_SECURITY_LOCKDOWN_LSM=y"
    "CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y"
    "CONFIG_SECURITY_LANDLOCK=y"
    "CONFIG_BPF_LSM=y"
    "CONFIG_EROFS_FS=y"
    "CONFIG_EROFS_FS_ZIP_ZSTD=y"
    "CONFIG_DM_VERITY=y"
    "CONFIG_DM_CRYPT=y"
    "CONFIG_EXT4_FS=y"
    "CONFIG_TCG_TPM=y"
    "CONFIG_KVM=y"
    "CONFIG_VIRTIO_FS=y"
    "CONFIG_WIREGUARD=y"
    "# CONFIG_CGROUP_V1 is not set"
)
for flag in "${required_kconfig[@]}"; do
    require_line "${KCONFIG}" "${flag}" "kernel-required"
done

forbidden_kconfig=(
    "CONFIG_DRM=y"
    "CONFIG_SOUND=y"
    "CONFIG_SND=y"
    "CONFIG_BT=y"
    "CONFIG_WLAN=y"
    "CONFIG_CGROUP_V1=y"
)
for flag in "${forbidden_kconfig[@]}"; do
    forbid_line "${KCONFIG}" "${flag}" "kernel-forbidden"
done

echo "==> Verifying immutable UKI cmdline (${CMDLINE})"
for token in "lockdown=integrity" "lsm=landlock,lockdown,yama,bpf" "sysctl.kernel.io_uring_disabled=2" "cgroup_no_v1=all" "ro"; do
    require_line "${CMDLINE}" "${token}" "cmdline-required"
done

echo "==> Verifying A/B GPT partition layout (${SFDISK})"
for part in 'name="ESP"' 'name="root-a"' 'name="verity-a"' 'name="root-b"' 'name="verity-b"' 'name="state"'; do
    require_line "${SFDISK}" "${part}" "partition-required"
done

echo "==> Verifying rootfs manifest (${MANIFEST})"
for item in 'filesystem = "erofs"' 'dm_verity = true' 'forbid_suid_sgid = true' 'default_source_date_epoch' '"/bin/sh"' '"/usr/sbin/sshd"' '"/usr/bin/sudo"'; do
    require_line "${MANIFEST}" "${item}" "manifest-required"
done

if [ "${failures}" -ne 0 ]; then
    echo "Manifest verification FAILED with ${failures} error(s)." >&2
    exit 1
fi

echo "PASS: All kernel KSPP, cmdline, A/B partition, and rootfs manifest checks succeeded."
