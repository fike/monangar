#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# QEMU + OVMF (UEFI) + swtpm (TPM 2.0) harness for PoC-1 boot and A/B rollback tests.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
DISK_IMG="${REPO_ROOT}/out/ibitus-disk.img"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/OVMF/OVMF_VARS_4M.fd}"
TPM_STATE="${IBITUS_TPM_STATE:-${REPO_ROOT}/tmp-swtpm}"
MEMORY_MB="${IBITUS_QEMU_MEMORY_MB:-2048}"
CPUS="${IBITUS_QEMU_CPUS:-2}"
HOST_PORT="${IBITUS_QEMU_HOST_PORT:-17443}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --disk)
            DISK_IMG="$2"
            shift 2
            ;;
        --host-port)
            HOST_PORT="$2"
            shift 2
            ;;
        --tpm-state)
            TPM_STATE="$2"
            shift 2
            ;;
        --allow-reboot)
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

TPM_SOCK="${TPM_STATE}/swtpm-sock"
OVMF_VARS_RUN="${TPM_STATE}/OVMF_VARS.fd"
qemu_cmd=(
    qemu-system-x86_64
    -machine "q35,smm=on,accel=kvm"
    -cpu host
    -smp "${CPUS}"
    -m "${MEMORY_MB}"
    -nographic
    -rtc base=utc
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
    -drive "if=pflash,format=raw,file=${OVMF_VARS_RUN}"
    -drive "if=virtio,format=raw,file=${DISK_IMG}"
    -device virtio-rng-pci
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${HOST_PORT}-:7443"
    -device "virtio-net-pci,netdev=net0"
    -chardev "socket,id=chrtpm,path=${TPM_SOCK}"
    -tpmdev "emulator,id=tpm0,chardev=chrtpm"
    -device "tpm-crb,tpmdev=tpm0"
)

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] swtpm socket --tpm2 --tpmstate dir=${TPM_STATE} --ctrl type=unixio,path=${TPM_SOCK},terminate --pid file=${TPM_STATE}/swtpm.pid"
    printf "[dry-run] %s\n" "${qemu_cmd[*]}"
    exit 0
fi

for req in qemu-system-x86_64 swtpm; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}' (use toolchain/Dockerfile)" >&2
        exit 1
    fi
done

if [ ! -f "${DISK_IMG}" ]; then
    echo "ERROR: disk image '${DISK_IMG}' not found" >&2
    exit 1
fi
if [ ! -f "${OVMF_CODE}" ] || [ ! -f "${OVMF_VARS_TEMPLATE}" ]; then
    echo "ERROR: OVMF firmware not found (${OVMF_CODE}, ${OVMF_VARS_TEMPLATE})" >&2
    exit 1
fi

mkdir -p "${TPM_STATE}"
cp -f "${OVMF_VARS_TEMPLATE}" "${OVMF_VARS_RUN}"
chmod u+w "${OVMF_VARS_RUN}"
swtpm socket --tpm2 --tpmstate "dir=${TPM_STATE}" --ctrl "type=unixio,path=${TPM_SOCK},terminate" --pid "file=${TPM_STATE}/swtpm.pid" --daemon
exec "${qemu_cmd[@]}"
