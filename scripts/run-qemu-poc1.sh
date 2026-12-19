#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# QEMU + OVMF (UEFI Secure Boot) + swtpm (TPM 2.0) harness for PoC-1 boot and A/B rollback tests.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
ALLOW_REBOOT=0
RESET_VARS=0
SMBIOS_SEED=""
ENABLE_WATCHDOG=0
DISK_IMG="${REPO_ROOT}/out/ibitus-disk.img"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/OVMF/OVMF_VARS_4M.snakeoil.fd}"
TPM_STATE="${IBITUS_TPM_STATE:-${REPO_ROOT}/tmp-swtpm}"
MEMORY_MB="${IBITUS_QEMU_MEMORY_MB:-2048}"
CPUS="${IBITUS_QEMU_CPUS:-2}"
HOST_PORT="${IBITUS_QEMU_HOST_PORT:-17443}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--disk PATH] [--host-port PORT] [--tpm-state DIR] [--ovmf-code PATH] [--ovmf-vars-template PATH] [--smbios-seed PATH] [--watchdog] [--allow-reboot] [--reset-vars]

Boots an IbitusOS GPT A/B disk image in QEMU/KVM + OVMF Secure Boot + swtpm TPM 2.0.
EOF
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: $1 requires a non-empty argument" >&2
        usage >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --disk)
            require_arg "$@"
            DISK_IMG="$2"
            shift 2
            ;;
        --host-port)
            require_arg "$@"
            HOST_PORT="$2"
            shift 2
            ;;
        --tpm-state)
            require_arg "$@"
            TPM_STATE="$2"
            shift 2
            ;;
        --ovmf-code)
            require_arg "$@"
            OVMF_CODE="$2"
            shift 2
            ;;
        --ovmf-vars-template)
            require_arg "$@"
            OVMF_VARS_TEMPLATE="$2"
            shift 2
            ;;
        --allow-reboot)
            ALLOW_REBOOT=1
            shift
            ;;
        --reset-vars)
            RESET_VARS=1
            shift
            ;;
        --smbios-seed)
            require_arg "$@"
            SMBIOS_SEED="$2"
            shift 2
            ;;
        --watchdog)
            ENABLE_WATCHDOG=1
            shift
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

if ! [[ "${HOST_PORT}" =~ ^[0-9]+$ ]] || [ "${HOST_PORT}" -lt 1 ] || [ "${HOST_PORT}" -gt 65535 ]; then
    echo "ERROR: --host-port must be 1..=65535, got '${HOST_PORT}'" >&2
    exit 2
fi

for opt_val in "${DISK_IMG}" "${OVMF_CODE}" "${OVMF_VARS_TEMPLATE}" "${TPM_STATE}"; do
    if [[ "${opt_val}" == *","* || "${opt_val}" == *$'\n'* || "${opt_val}" == *$'\r'* ]]; then
        echo "ERROR: refusing path containing comma or control newline for QEMU option safety: '${opt_val}'" >&2
        exit 2
    fi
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
if [ "${ALLOW_REBOOT}" -eq 0 ]; then
    qemu_cmd+=(-no-reboot)
fi
if [ -n "${SMBIOS_SEED}" ]; then
    if [[ "${SMBIOS_SEED}" == *","* || "${SMBIOS_SEED}" == *$'\n'* || "${SMBIOS_SEED}" == *$'\r'* ]]; then
        echo "ERROR: refusing --smbios-seed containing comma or control newline: '${SMBIOS_SEED}'" >&2
        exit 2
    fi
    if [ "${DRY_RUN}" -eq 0 ]; then
        if [ -L "${SMBIOS_SEED}" ] || [ ! -f "${SMBIOS_SEED}" ]; then
            echo "ERROR: --smbios-seed must be a regular non-symlink file: '${SMBIOS_SEED}'" >&2
            exit 1
        fi
        smbios_size="$(stat -c '%s' "${SMBIOS_SEED}")"
        if [ "${smbios_size}" -eq 0 ] || [ "${smbios_size}" -gt 65536 ]; then
            echo "ERROR: --smbios-seed size (${smbios_size} B) must be within 1..=65536 bytes" >&2
            exit 1
        fi
    fi
    qemu_cmd+=(-smbios "type=11,path=${SMBIOS_SEED}")
fi
if [ "${ENABLE_WATCHDOG}" -eq 1 ]; then
    qemu_cmd+=(-device i6300esb -watchdog-action reset)
fi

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
if [ ! -f "${OVMF_VARS_RUN}" ] || [ "${RESET_VARS}" -eq 1 ]; then
    cp -f "${OVMF_VARS_TEMPLATE}" "${OVMF_VARS_RUN}"
    chmod u+w "${OVMF_VARS_RUN}"
fi

QEMU_CHILD_PID=""
# shellcheck disable=SC2329
cleanup() {
    set +e
    if [ -n "${QEMU_CHILD_PID}" ] && kill -0 "${QEMU_CHILD_PID}" 2>/dev/null; then
        kill "${QEMU_CHILD_PID}" 2>/dev/null || true
        wait "${QEMU_CHILD_PID}" 2>/dev/null || true
    fi
    if [ -f "${TPM_STATE}/swtpm.pid" ]; then
        swtpm_pid="$(cat "${TPM_STATE}/swtpm.pid" 2>/dev/null || true)"
        if [ -n "${swtpm_pid}" ] && kill -0 "${swtpm_pid}" 2>/dev/null; then
            kill "${swtpm_pid}" 2>/dev/null || true
        fi
    fi
}
trap cleanup EXIT INT TERM

rm -f "${TPM_SOCK}"
swtpm socket --tpm2 --tpmstate "dir=${TPM_STATE}" --ctrl "type=unixio,path=${TPM_SOCK},terminate" --pid "file=${TPM_STATE}/swtpm.pid" --daemon
swtpm_ready=0
for _ in $(seq 1 100); do
    if [ -S "${TPM_SOCK}" ]; then
        swtpm_ready=1
        break
    fi
    sleep 0.05
done
if [ "${swtpm_ready}" -ne 1 ]; then
    echo "ERROR: swtpm failed to create control socket at '${TPM_SOCK}' within 5s" >&2
    exit 1
fi
"${qemu_cmd[@]}" &
QEMU_CHILD_PID=$!
set +e
wait "${QEMU_CHILD_PID}"
rc=$?
QEMU_CHILD_PID=""
exit "${rc}"
