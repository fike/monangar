#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assembles a deterministically signed UKI and rootless GPT A/B disk image (ESP + EROFS + dm-verity).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
FORMAT_STATE=0
STATE_SEED_DIR=""
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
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
Usage: $(basename "$0") [--dry-run] [--format-state] [--state-seed-dir DIR] --kernel PATH --erofs PATH --verity PATH \\
           --verity-env PATH --uefi-key PATH --uefi-cert PATH [--out-dir DIR] \\
           [--extra-cmdline STR] [--source-date-epoch SECS]

Builds a deterministic signed Unified Kernel Image (UKI) embedding fail-closed
dm-mod.create verity parameters (restart_on_corruption) and packs ESP, root-a (EROFS),
verity-a, and optional deterministic ext4 state into a 5 GiB GPT A/B disk image without root.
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
        --format-state)
            FORMAT_STATE=1
            shift
            ;;
        --state-seed-dir)
            require_arg "$@"
            STATE_SEED_DIR="$2"
            shift 2
            ;;
        --kernel)
            require_arg "$@"
            KERNEL="$2"
            shift 2
            ;;
        --erofs)
            require_arg "$@"
            EROFS="$2"
            shift 2
            ;;
        --verity)
            require_arg "$@"
            VERITY="$2"
            shift 2
            ;;
        --verity-env)
            require_arg "$@"
            VERITY_ENV="$2"
            shift 2
            ;;
        --out-dir)
            require_arg "$@"
            OUT_DIR="$2"
            shift 2
            ;;
        --uefi-key)
            require_arg "$@"
            UEFI_KEY="$2"
            shift 2
            ;;
        --uefi-cert)
            require_arg "$@"
            UEFI_CERT="$2"
            shift 2
            ;;
        --extra-cmdline)
            require_arg "$@"
            EXTRA_CMDLINE="$2"
            shift 2
            ;;
        --source-date-epoch)
            require_arg "$@"
            SOURCE_DATE_EPOCH="$2"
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

case "${OUT_DIR}" in
    ""|"/"|"/bin"|"/bin/"*|"/boot"|"/boot/"*|"/dev"|"/dev/"*|"/etc"|"/etc/"*|"/lib"|"/lib/"*|"/lib64"|"/lib64/"*|"/proc"|"/proc/"*|"/root"|"/root/"*|"/sbin"|"/sbin/"*|"/sys"|"/sys/"*|"/usr"|"/usr/"*)
        echo "ERROR: refusing unsafe --out-dir path '${OUT_DIR}'" >&2
        exit 2
        ;;
esac

if ! [[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: --source-date-epoch / SOURCE_DATE_EPOCH must be an integer, got '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would validate ${VERITY_ENV} strictly and verify --extra-cmdline safety"
    echo "[dry-run] Would compose UKI cmdline from kernel/cmdline.txt + dm-mod.create (restart_on_corruption) -> ${OUT_DIR}/ibitus-slot-a.efi"
    echo "[dry-run] Would deterministically sign UKI Authenticode PKCS#7 (SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH}) and verify with sbverify"
    echo "[dry-run] Would inspect .cmdline section via ukify inspect to assert dm-mod.create quoting + restart_on_corruption"
    echo "[dry-run] Would create deterministic 5 GiB GPT image via sfdisk < image/partitions-ab.sfdisk and populate ESP/root-a/verity-a/ext4 rootlessly"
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

for req in sbsign sbattach sbverify openssl sfdisk mkfs.vfat mmd mcopy truncate dd python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

if [ ! -x /usr/bin/ukify ] || [ ! -x /usr/bin/python3 ]; then
    echo "ERROR: /usr/bin/ukify or /usr/bin/python3 missing" >&2
    exit 1
fi

export SOURCE_DATE_EPOCH
export TZ=UTC
export LC_ALL=C

DATA_BLOCKS=0
NUM_SECTORS=0
HASH_START_BLOCK=0
ROOT_HASH=""
SALT=""
eval "$(
    /usr/bin/python3 - "${VERITY_ENV}" "${EXTRA_CMDLINE}" <<'PY'
import re
import shlex
import sys

verity_path, extra_cmdline = sys.argv[1:3]
expected_ints = {"DATA_BLOCKS", "NUM_SECTORS", "HASH_START_BLOCK"}
expected_hex64 = {"ROOT_HASH", "SALT"}
allowed_keys = expected_ints | expected_hex64
parsed = {}

with open(verity_path, "r", encoding="utf-8") as fh:
    for lineno, raw in enumerate(fh, 1):
        line = raw.rstrip("\r\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if "=" not in line:
            raise SystemExit(f"ERROR: malformed line {lineno} in {verity_path}")
        key, val = line.split("=", 1)
        if key not in allowed_keys:
            raise SystemExit(f"ERROR: unexpected key {key!r} at {verity_path}:{lineno}")
        if key in parsed:
            raise SystemExit(f"ERROR: duplicate key {key!r} at {verity_path}:{lineno}")
        if key in expected_ints and not re.fullmatch(r"[0-9]+", val):
            raise SystemExit(f"ERROR: invalid integer value for {key} at {verity_path}:{lineno}")
        if key in expected_hex64 and not re.fullmatch(r"[0-9a-f]{64}", val):
            raise SystemExit(f"ERROR: invalid 64-hex value for {key} at {verity_path}:{lineno}")
        parsed[key] = val

missing = sorted(allowed_keys - set(parsed))
if missing:
    raise SystemExit(f"ERROR: {verity_path} missing required variable(s): {', '.join(missing)}")

for bad_ch in ("\n", "\r", "\x00", "'", '"', "`", "$", ";", "|", "&", ">", "<"):
    if bad_ch in extra_cmdline:
        raise SystemExit(f"ERROR: forbidden shell character {bad_ch!r} in --extra-cmdline")

forbidden_prefixes = (
    "init=",
    "root=",
    "dm-mod.create=",
    "lockdown=",
    "lsm=",
    "selinux=",
    "apparmor=",
    "cgroup_no_v1=",
    "sysctl.kernel.io_uring_disabled=",
    "vsyscall=",
    "page_alloc.shuffle=",
    "mitigations=",
    "slub_debug=",
)
forbidden_exact = {"rw", "single", "emergency", "rescue", "rd.break", "nokaslr"}

for tok in extra_cmdline.split():
    low = tok.lower()
    if low in forbidden_exact or any(low.startswith(p) for p in forbidden_prefixes):
        raise SystemExit(f"ERROR: forbidden security-override token {tok!r} in --extra-cmdline")

for k, v in sorted(parsed.items()):
    print(f"{k}={shlex.quote(v)}")
PY
)"

CMDLINE_FILE="${REPO_ROOT}/kernel/cmdline.txt"
PARTITIONS_FILE="${REPO_ROOT}/image/partitions-ab.sfdisk"
BASE_CMDLINE="$(grep -vE '^[[:space:]]*(#|$)' "${CMDLINE_FILE}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"

DM_TABLE="verity-root,,,ro, 0 ${NUM_SECTORS} verity 1 /dev/vda2 /dev/vda3 4096 4096 ${DATA_BLOCKS} ${HASH_START_BLOCK} sha256 ${ROOT_HASH} ${SALT} 1 restart_on_corruption"
FULL_CMDLINE="${BASE_CMDLINE} init=/usr/libexec/ibitus/ipisd dm-mod.create=\"${DM_TABLE}\" root=/dev/dm-0 rootfstype=erofs rootwait ${EXTRA_CMDLINE}"

mkdir -p "${OUT_DIR}"
CMDLINE_TMP="${OUT_DIR}/uki-cmdline.txt"
OS_RELEASE_TMP="${OUT_DIR}/os-release"
UKI_RAW="${OUT_DIR}/ibitus-slot-a.unsigned.efi"
UKI_OUT="${OUT_DIR}/ibitus-slot-a.efi"
UKI_P7="${OUT_DIR}/ibitus-slot-a.p7"
ESP_IMG="${OUT_DIR}/esp.img"
ESP_STAGE="${OUT_DIR}/esp-stage"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"

rm -f "${UKI_RAW}" "${UKI_OUT}" "${UKI_P7}"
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

# Pin PE COFF header TimeDateStamp to SOURCE_DATE_EPOCH before Authenticode hashing.
/usr/bin/python3 - "${UKI_RAW}" "${SOURCE_DATE_EPOCH}" <<'PY'
import sys
import pefile

efi_path, epoch = sys.argv[1], int(sys.argv[2]) & 0xFFFFFFFF
pe = pefile.PE(efi_path)
pe.FILE_HEADER.TimeDateStamp = epoch
pe.OPTIONAL_HEADER.CheckSum = pe.generate_checksum()
pe.write(efi_path)
pe.close()
PY

echo "==> Deterministically signing UKI Authenticode PKCS#7 (epoch=${SOURCE_DATE_EPOCH}) and verifying"
# Construct a reproducible Authenticode SignedData signature with pinned signingTime so identical
# inputs yield identical PE binaries without disabling UEFI Secure Boot verification.
/usr/bin/python3 - "${UKI_RAW}" "${UEFI_KEY}" "${UEFI_CERT}" "${UKI_P7}" "${SOURCE_DATE_EPOCH}" <<'PY'
import datetime
import hashlib
import subprocess
import sys

efi_path, key_path, cert_path, out_p7, epoch_s = sys.argv[1:6]
epoch = int(epoch_s)


def der_len(n: int) -> bytes:
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der_tlv(tag: int, body: bytes) -> bytes:
    return bytes([tag]) + der_len(len(body)) + body


def read_tlv(buf: bytes, off: int):
    tag = buf[off]
    l0 = buf[off + 1]
    if l0 < 0x80:
        hlen, length = 2, l0
    else:
        nb = l0 & 0x7F
        hlen = 2 + nb
        length = int.from_bytes(buf[off + 2 : off + hlen], "big")
    return tag, off + hlen, length, off + hlen + length


raw_tmp = out_p7 + ".raw"
subprocess.run(
    ["sbsign", "--detached", "--key", key_path, "--cert", cert_path, "--output", raw_tmp, efi_path],
    check=True,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
raw_p7 = open(raw_tmp, "rb").read()

_, p, _, _ = read_tlv(raw_p7, 0)
_, _, _, p = read_tlv(raw_p7, p)
_, p, _, _ = read_tlv(raw_p7, p)
_, p, _, _ = read_tlv(raw_p7, p)
_, _, _, p = read_tlv(raw_p7, p)
_, _, _, p = read_tlv(raw_p7, p)
ci_start = p
_, ci_val, _, ci_end = read_tlv(raw_p7, ci_start)
content_info_der = raw_p7[ci_start:ci_end]
_, _, _, q = read_tlv(raw_p7, ci_val)
_, spc_wrap_val, spc_wrap_len, _ = read_tlv(raw_p7, q)
spc_der = raw_p7[spc_wrap_val : spc_wrap_val + spc_wrap_len]
_, spc_body_off, spc_body_len, _ = read_tlv(spc_der, 0)
spc_digest = hashlib.sha256(spc_der[spc_body_off : spc_body_off + spc_body_len]).digest()

cert_der = subprocess.check_output(["openssl", "x509", "-in", cert_path, "-outform", "DER"])
_, tbs_off, _, _ = read_tlv(cert_der, 0)
_, p, _, _ = read_tlv(cert_der, tbs_off)
tag, _, _, nxt = read_tlv(cert_der, p)
if tag == 0xA0:
    p = nxt
ser_start = p
_, _, _, p = read_tlv(cert_der, p)
serial_der = cert_der[ser_start:p]
_, _, _, p = read_tlv(cert_der, p)
iss_start = p
_, _, _, p = read_tlv(cert_der, p)
issuer_der = cert_der[iss_start:p]

oid_signed_data = bytes.fromhex("06092a864886f70d010702")
oid_sha256 = bytes.fromhex("0609608648016503040201")
oid_rsa_enc = bytes.fromhex("06092a864886f70d010101")
oid_content_type = bytes.fromhex("06092a864886f70d010903")
oid_signing_time = bytes.fromhex("06092a864886f70d010905")
oid_msg_digest = bytes.fromhex("06092a864886f70d010904")
oid_spc_indirect = bytes.fromhex("060a2b060104018237020104")

alg_sha256 = der_tlv(0x30, oid_sha256 + b"\x05\x00")
alg_rsa = der_tlv(0x30, oid_rsa_enc + b"\x05\x00")

dt = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc)
utctime = dt.strftime("%y%m%d%H%M%SZ").encode("ascii")

attr_ct = der_tlv(0x30, oid_content_type + der_tlv(0x31, oid_spc_indirect))
attr_st = der_tlv(0x30, oid_signing_time + der_tlv(0x31, der_tlv(0x17, utctime)))
attr_md = der_tlv(0x30, oid_msg_digest + der_tlv(0x31, der_tlv(0x04, spc_digest)))
attrs_sorted = b"".join(sorted([attr_ct, attr_st, attr_md]))

sig_bytes = subprocess.run(
    ["openssl", "dgst", "-sha256", "-sign", key_path],
    input=der_tlv(0x31, attrs_sorted),
    capture_output=True,
    check=True,
).stdout

signer_info = der_tlv(
    0x30,
    der_tlv(0x02, b"\x01")
    + der_tlv(0x30, issuer_der + serial_der)
    + alg_sha256
    + der_tlv(0xA0, attrs_sorted)
    + alg_rsa
    + der_tlv(0x04, sig_bytes),
)
signed_data = der_tlv(
    0x30,
    der_tlv(0x02, b"\x01")
    + der_tlv(0x31, alg_sha256)
    + content_info_der
    + der_tlv(0xA0, cert_der)
    + der_tlv(0x31, signer_info),
)
with open(out_p7, "wb") as fh:
    fh.write(der_tlv(0x30, oid_signed_data + der_tlv(0xA0, signed_data)))
PY

cp -f "${UKI_RAW}" "${UKI_OUT}"
sbattach --attach "${UKI_P7}" "${UKI_OUT}"
rm -f "${UKI_RAW}" "${UKI_P7}" "${UKI_P7}.raw"
sbverify --cert "${UEFI_CERT}" "${UKI_OUT}"

echo "==> Verifying .cmdline section inside UKI"
inspected="$(/usr/bin/python3 /usr/bin/ukify inspect "${UKI_OUT}")"
if ! grep -Fq 'dm-mod.create="verity-root' <<< "${inspected}" || ! grep -Fq 'restart_on_corruption' <<< "${inspected}"; then
    echo "ERROR: UKI .cmdline missing quoted dm-mod.create table or restart_on_corruption" >&2
    printf '%s\n' "${inspected}" >&2
    exit 1
fi

echo "==> Partitioning 5 GiB sparse GPT disk (${DISK_IMG})"
rm -f "${DISK_IMG}"
truncate -s 5G "${DISK_IMG}"
sfdisk "${DISK_IMG}" < "${PARTITIONS_FILE}" >/dev/null

ESP_START=0
ESP_SECTORS=0
ROOT_A_START=0
ROOT_A_SECTORS=0
VERITY_A_START=0
VERITY_A_SECTORS=0
STATE_START=0
STATE_SECTORS=0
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

echo "==> Building deterministic FAT32 ESP (${ESP_SECTORS} sectors) and writing GPT partitions"
rm -rf "${ESP_STAGE}" "${ESP_IMG}"
mkdir -p "${ESP_STAGE}/EFI/BOOT"
cp -f "${UKI_OUT}" "${ESP_STAGE}/EFI/BOOT/BOOTX64.EFI"
touch -d "@${SOURCE_DATE_EPOCH}" "${ESP_STAGE}/EFI/BOOT/BOOTX64.EFI" "${ESP_STAGE}/EFI/BOOT" "${ESP_STAGE}/EFI" "${ESP_STAGE}"

truncate -s $((ESP_SECTORS * 512)) "${ESP_IMG}"
mkfs.vfat -F 32 --invariant -i 49424954 -n "IBITUSESP" "${ESP_IMG}" >/dev/null
mcopy -s -m -i "${ESP_IMG}" "${ESP_STAGE}/EFI" ::/
rm -rf "${ESP_STAGE}"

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
    if [ -n "${STATE_SEED_DIR}" ]; then
        if [ ! -d "${STATE_SEED_DIR}" ]; then
            echo "ERROR: --state-seed-dir '${STATE_SEED_DIR}' does not exist or is not a directory" >&2
            exit 1
        fi
        cp -a "${STATE_SEED_DIR}/." "${STATE_SEED}/"
    fi
    find "${STATE_SEED}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
    truncate -s "${STATE_EXT4_BYTES}" "${STATE_IMG}"
    E2FSPROGS_FAKE_TIME="${SOURCE_DATE_EPOCH}" "${MKFS_EXT4}" -q -F \
        -U 66666666-7777-4888-8999-aaaaaaaaaaaa \
        -E hash_seed=66666666-7777-4888-8999-aaaaaaaaaaaa \
        -O ^orphan_file,^metadata_csum_seed \
        -L "ibitus-state" \
        -d "${STATE_SEED}" \
        "${STATE_IMG}" >/dev/null
    dd if="${STATE_IMG}" of="${DISK_IMG}" bs=512 seek="${STATE_START}" conv=notrunc status=none
    echo "Formatted deterministic ext4 state partition on GPT partition 6 (${STATE_EXT4_BYTES} B)"
fi

echo "Assembled signed UKI + GPT A/B disk image: ${DISK_IMG}"
