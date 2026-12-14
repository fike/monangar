#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assembles a signed UKI and rootless GPT A/B disk image (ESP + EROFS + dm-verity).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
FORMAT_STATE=0
KERNEL=""
EROFS=""
VERITY=""
VERITY_ENV=""
OUT_DIR="${REPO_ROOT}/out"
UEFI_KEY=""
UEFI_CERT=""
EXTRA_CMDLINE="console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-poc1:eth0:off"
EFI_STUB="${IBITUS_EFI_STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--format-state] --kernel PATH --erofs PATH --verity PATH \\
           --verity-env PATH --uefi-key PATH --uefi-cert PATH [--out-dir DIR] \\
           [--extra-cmdline STR]

Builds a signed Unified Kernel Image (UKI) embedding dm-mod.create verity parameters
and packs ESP, root-a (EROFS), verity-a, and optional ext4 state into a 5 GiB GPT A/B disk image without root.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --format-state)
            FORMAT_STATE=1
            shift
            ;;
        --kernel)
            KERNEL="$2"
            shift 2
            ;;
        --erofs)
            EROFS="$2"
            shift 2
            ;;
        --verity)
            VERITY="$2"
            shift 2
            ;;
        --verity-env)
            VERITY_ENV="$2"
            shift 2
            ;;
        --out-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        --uefi-key)
            UEFI_KEY="$2"
            shift 2
            ;;
        --uefi-cert)
            UEFI_CERT="$2"
            shift 2
            ;;
        --extra-cmdline)
            EXTRA_CMDLINE="$2"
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

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would compose UKI cmdline from kernel/cmdline.txt + dm-mod.create verity-root -> ${OUT_DIR}/ibitus-slot-a.efi"
    echo "[dry-run] Would sign UKI with sbsign and verify Authenticode signature with sbverify"
    echo "[dry-run] Would inspect .cmdline section via ukify inspect to assert dm-mod.create quoting"
    echo "[dry-run] Would create 5 GiB GPT image via sfdisk < image/partitions-ab.sfdisk and populate ESP/root-a/verity-a rootlessly"
    exit 0
fi

for var_name in KERNEL EROFS VERITY VERITY_ENV UEFI_KEY UEFI_CERT; do
    if [ -z "${!var_name}" ] || [ ! -f "${!var_name}" ]; then
        echo "ERROR: missing or non-existent required file for ${var_name}: '${!var_name}'" >&2
        exit 1
    fi
done

if [ ! -f "${EFI_STUB}" ]; then
    echo "ERROR: systemd-boot EFI stub not found at ${EFI_STUB}" >&2
    exit 1
fi

for req in sbsign sbverify sfdisk mkfs.vfat mmd mcopy truncate dd python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

if [ ! -x /usr/bin/ukify ] || [ ! -x /usr/bin/python3 ]; then
    echo "ERROR: /usr/bin/ukify or /usr/bin/python3 missing" >&2
    exit 1
fi

# shellcheck source=/dev/null
source "${VERITY_ENV}"
for v in DATA_BLOCKS NUM_SECTORS ROOT_HASH SALT HASH_START_BLOCK; do
    if [ -z "${!v:-}" ]; then
        echo "ERROR: ${VERITY_ENV} missing required variable '${v}'" >&2
        exit 1
    fi
done

CMDLINE_FILE="${REPO_ROOT}/kernel/cmdline.txt"
PARTITIONS_FILE="${REPO_ROOT}/image/partitions-ab.sfdisk"
BASE_CMDLINE="$(grep -vE '^[[:space:]]*(#|$)' "${CMDLINE_FILE}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"

DM_TABLE="verity-root,,,ro, 0 ${NUM_SECTORS} verity 1 /dev/vda2 /dev/vda3 4096 4096 ${DATA_BLOCKS} ${HASH_START_BLOCK} sha256 ${ROOT_HASH} ${SALT}"
FULL_CMDLINE="${BASE_CMDLINE} init=/usr/libexec/ibitus/ipisd dm-mod.create=\"${DM_TABLE}\" root=/dev/dm-0 rootfstype=erofs rootwait ${EXTRA_CMDLINE}"

mkdir -p "${OUT_DIR}"
CMDLINE_TMP="${OUT_DIR}/uki-cmdline.txt"
OS_RELEASE_TMP="${OUT_DIR}/os-release"
UKI_RAW="${OUT_DIR}/ibitus-slot-a.unsigned.efi"
UKI_OUT="${OUT_DIR}/ibitus-slot-a.efi"
ESP_IMG="${OUT_DIR}/esp.img"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"

printf '%s\n' "${FULL_CMDLINE}" > "${CMDLINE_TMP}"
cat > "${OS_RELEASE_TMP}" <<EOF
NAME="IbitusOS"
ID=ibitusos
VERSION_ID="0.1.0-poc1"
PRETTY_NAME="IbitusOS 0.1.0 (PoC-1)"
EOF

echo "==> Building UKI (${UKI_OUT})"
# Invoke /usr/bin/python3 explicitly so user shims (e.g. pyenv) do not shadow system python3-pefile.
/usr/bin/python3 /usr/bin/ukify build \
    --linux="${KERNEL}" \
    --cmdline="@${CMDLINE_TMP}" \
    --os-release="@${OS_RELEASE_TMP}" \
    --stub="${EFI_STUB}" \
    --output="${UKI_RAW}"

echo "==> Signing UKI with sbsign and verifying with sbverify"
sbsign --key "${UEFI_KEY}" --cert "${UEFI_CERT}" --output "${UKI_OUT}" "${UKI_RAW}"
rm -f "${UKI_RAW}"
sbverify --cert "${UEFI_CERT}" "${UKI_OUT}"

echo "==> Verifying .cmdline section inside UKI"
inspected="$(/usr/bin/python3 /usr/bin/ukify inspect "${UKI_OUT}")"
if ! grep -Fq 'dm-mod.create="verity-root' <<< "${inspected}"; then
    echo "ERROR: UKI .cmdline did not preserve quoted dm-mod.create table" >&2
    printf '%s\n' "${inspected}" >&2
    exit 1
fi

echo "==> Partitioning 5 GiB sparse GPT disk (${DISK_IMG})"
rm -f "${DISK_IMG}"
truncate -s 5G "${DISK_IMG}"
sfdisk "${DISK_IMG}" < "${PARTITIONS_FILE}"

eval "$(
    sfdisk --json "${DISK_IMG}" | /usr/bin/python3 -c '
import json, sys
data = json.load(sys.stdin)
parts = {p["name"]: p for p in data["partitiontable"]["partitions"] if "name" in p}
for key, label in [("ESP", "ESP"), ("ROOT_A", "root-a"), ("VERITY_A", "verity-a"), ("STATE", "state")]:
    p = parts[label]
    start = int(p["start"])
    size = int(p["size"])
    print(f"{key}_START={start}")
    print(f"{key}_SECTORS={size}")
'
)"

erofs_bytes="$(stat -c '%s' "${EROFS}")"
verity_bytes="$(stat -c '%s' "${VERITY}")"
if [ "${erofs_bytes}" -gt $((ROOT_A_SECTORS * 512)) ]; then
    echo "ERROR: EROFS image (${erofs_bytes} B) exceeds root-a partition ($((ROOT_A_SECTORS * 512)) B)" >&2
    exit 1
fi
if [ "${verity_bytes}" -gt $((VERITY_A_SECTORS * 512)) ]; then
    echo "ERROR: verity hash tree (${verity_bytes} B) exceeds verity-a partition ($((VERITY_A_SECTORS * 512)) B)" >&2
    exit 1
fi

echo "==> Building FAT32 ESP (${ESP_SECTORS} sectors) and writing GPT partitions"
rm -f "${ESP_IMG}"
truncate -s $((ESP_SECTORS * 512)) "${ESP_IMG}"
mkfs.vfat -F 32 -n "IBITUSESP" "${ESP_IMG}" >/dev/null
mmd -i "${ESP_IMG}" ::/EFI ::/EFI/BOOT
mcopy -i "${ESP_IMG}" "${UKI_OUT}" ::/EFI/BOOT/BOOTX64.EFI

dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
dd if="${EROFS}" of="${DISK_IMG}" bs=512 seek="${ROOT_A_START}" conv=notrunc status=none
dd if="${VERITY}" of="${DISK_IMG}" bs=512 seek="${VERITY_A_START}" conv=notrunc status=none

if [ "${FORMAT_STATE}" -eq 1 ]; then
    MKFS_EXT4="${MKFS_EXT4_BIN:-$(command -v mkfs.ext4 || echo /usr/sbin/mkfs.ext4)}"
    if [ ! -x "${MKFS_EXT4}" ]; then
        echo "ERROR: mkfs.ext4 not found (${MKFS_EXT4})" >&2
        exit 1
    fi
    STATE_BYTES=$((STATE_SECTORS * 512))
    STATE_EXT4_BYTES=$((128 * 1024 * 1024))
    if [ "${STATE_EXT4_BYTES}" -gt "${STATE_BYTES}" ]; then
        echo "ERROR: state partition (${STATE_BYTES} B) smaller than 128 MiB" >&2
        exit 1
    fi
    STATE_SEED="${OUT_DIR}/state-seed"
    STATE_IMG="${OUT_DIR}/state.ext4"
    rm -rf "${STATE_SEED}" "${STATE_IMG}"
    mkdir -p "${STATE_SEED}"
    truncate -s "${STATE_EXT4_BYTES}" "${STATE_IMG}"
    "${MKFS_EXT4}" -q -F -O ^orphan_file,^metadata_csum_seed -L "ibitus-state" -d "${STATE_SEED}" "${STATE_IMG}" >/dev/null
    dd if="${STATE_IMG}" of="${DISK_IMG}" bs=512 seek="${STATE_START}" conv=notrunc status=none
    echo "Formatted persistent ext4 state partition on GPT partition 6 (${STATE_EXT4_BYTES} B)"
fi

echo "Assembled signed UKI + GPT A/B disk image: ${DISK_IMG}"
