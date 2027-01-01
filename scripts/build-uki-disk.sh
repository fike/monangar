#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assembles deterministically signed Slot A/B UKIs + systemd-boot and rootless GPT A/B disk image.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=0
FORMAT_STATE=0
STATE_SEED_DIR=""
LUKS_KEYFILE=""
DAY0_SEED=""
PCR_POLICY=""
SLOT_B_TRIES=0
PROD_PROFILE=0
OS_VERSION="0.2.0"
DISK_UUID_SEED="${IBITUS_DISK_UUID_SEED:-}"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
DISK_SIZE_GIB="${IBITUS_DISK_SIZE_GIB:-8}"
KERNEL=""
EROFS=""
VERITY=""
VERITY_ENV=""
OUT_DIR="${REPO_ROOT}/out"
UEFI_KEY=""
UEFI_CERT=""
EXTRA_CMDLINE=""
EFI_STUB="${IBITUS_EFI_STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"
SYSTEMD_BOOT_EFI="${IBITUS_SYSTEMD_BOOT_EFI:-/usr/lib/systemd/boot/efi/systemd-bootx64.efi}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--format-state] [--state-seed-dir DIR] [--luks-keyfile PATH] \\
           [--day0-seed PATH] [--pcr-policy PATH] [--slot-b-tries N] [--prod-profile] [--os-version X.Y.Z] [--disk-uuid-seed STR] --kernel PATH --erofs PATH \\
           --verity PATH --verity-env PATH --uefi-key PATH --uefi-cert PATH [--out-dir DIR] \\
           [--extra-cmdline STR] [--source-date-epoch SECS]

Builds deterministically signed Unified Kernel Images (Slot A and Slot B) embedding fail-closed
PARTUUID dm-mod.create verity parameters (restart_on_corruption) plus signed systemd-boot, and
packs ESP (plus optional read-only Day-0 seed and Slot B boot counting), root-a/verity-a,
root-b/verity-b, and optional ext4 or LUKS2 state into an 8 GiB sparse GPT A/B disk image.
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
        --luks-keyfile)
            require_arg "$@"
            LUKS_KEYFILE="$2"
            shift 2
            ;;
        --day0-seed)
            require_arg "$@"
            DAY0_SEED="$2"
            shift 2
            ;;
        --pcr-policy)
            require_arg "$@"
            PCR_POLICY="$2"
            shift 2
            ;;
        --slot-b-tries)
            require_arg "$@"
            SLOT_B_TRIES="$2"
            shift 2
            ;;
        --prod-profile)
            PROD_PROFILE=1
            shift
            ;;
        --os-version)
            require_arg "$@"
            OS_VERSION="$2"
            shift 2
            ;;
        --disk-uuid-seed)
            require_arg "$@"
            DISK_UUID_SEED="$2"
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
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --extra-cmdline requires an argument (empty string permitted)" >&2
                usage >&2
                exit 2
            fi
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

if ! ibitus_validate_safe_dir "--out-dir" "${OUT_DIR}" "${REPO_ROOT}" --allow-tmp; then
    exit 2
fi
if ! ibitus_validate_semver_version "--os-version" "${OS_VERSION}" '^[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$'; then
    exit 2
fi

if ! [[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: --source-date-epoch / SOURCE_DATE_EPOCH must be an integer, got '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi
if ! [[ "${DISK_SIZE_GIB}" =~ ^[0-9]+$ ]] || [ "${DISK_SIZE_GIB}" -lt 8 ]; then
    echo "ERROR: IBITUS_DISK_SIZE_GIB must be an integer >= 8, got '${DISK_SIZE_GIB}'" >&2
    exit 2
fi
if ! [[ "${SLOT_B_TRIES}" =~ ^[0-9]+$ ]] || [ "${SLOT_B_TRIES}" -gt 10 ]; then
    echo "ERROR: --slot-b-tries must be an integer in 0..=10, got '${SLOT_B_TRIES}'" >&2
    exit 2
fi
if [ -n "${DISK_UUID_SEED}" ] && ! [[ "${DISK_UUID_SEED}" =~ ^[A-Za-z0-9._:-]{1,128}$ ]]; then
    echo "ERROR: --disk-uuid-seed must match ^[A-Za-z0-9._:-]{1,128}$, got '${DISK_UUID_SEED}'" >&2
    exit 2
fi
if [ -n "${LUKS_KEYFILE}" ] && [ -n "${STATE_SEED_DIR}" ]; then
    echo "ERROR: --luks-keyfile cannot be combined with --state-seed-dir (rootless LUKS2 header format only)" >&2
    exit 2
fi
if [ -n "${LUKS_KEYFILE}" ] && [ "${DRY_RUN}" -eq 0 ]; then
    if ! LUKS_KEYFILE_ABS="$(ibitus_reject_symlink_path "--luks-keyfile" "${LUKS_KEYFILE}")"; then
        exit 1
    fi
    if [ ! -f "${LUKS_KEYFILE_ABS}" ]; then
        echo "ERROR: --luks-keyfile must be a regular non-symlink file: '${LUKS_KEYFILE}'" >&2
        exit 1
    fi
    luks_key_bytes="$(stat -c '%s' "${LUKS_KEYFILE_ABS}")"
    if [ "${luks_key_bytes}" -lt 32 ]; then
        echo "ERROR: --luks-keyfile must contain at least 32 raw bytes of entropy, got ${luks_key_bytes} byte(s)" >&2
        exit 1
    fi
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would validate ${VERITY_ENV} strictly and enforce --extra-cmdline allowlist (console=, ip=, loglevel=)"
    echo "[dry-run] Would compose Slot A/B UKIs with PARTUUID dm-mod.waitfor + dm-mod.create (restart_on_corruption) -> ${OUT_DIR}/ibitus-slot-{a,b}.efi"
    echo "[dry-run] Would deterministically sign systemd-boot + Slot A/B UKIs (SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH}) and verify with sbverify"
    echo "[dry-run] Would inspect .cmdline sections via ukify inspect with strict normalized token validation"
    echo "[dry-run] Would create deterministic ${DISK_SIZE_GIB} GiB GPT image via sfdisk < image/partitions-ab.sfdisk and populate ESP/root-{a,b}/verity-{a,b}/ext4 rootlessly"
    if [ -n "${PCR_POLICY}" ]; then
        echo "[dry-run] Would embed signed PCR policy bundle ${PCR_POLICY} at ::/EFI/ibitus/pcr-policy.json"
    fi
    if [ "${PROD_PROFILE}" -eq 1 ]; then
        echo "[dry-run] Would append strict production PID 1 flags: -- --require-luks2 --require-watchdog"
    fi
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
if [ ! -f "${SYSTEMD_BOOT_EFI}" ]; then
    echo "ERROR: systemd-boot binary not found at ${SYSTEMD_BOOT_EFI}" >&2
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

PARTITIONS_TEMPLATE="${REPO_ROOT}/image/partitions-ab.sfdisk"
CMDLINE_FILE="${REPO_ROOT}/kernel/cmdline.txt"

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

PARTITIONS_FILE="${PARTITIONS_TEMPLATE}"
STATE_FS_UUID="66666666-7777-4888-8999-aaaaaaaaaaaa"
if [ -n "${DISK_UUID_SEED}" ]; then
    PARTITIONS_FILE="${WORK_DIR}/partitions.sfdisk"
    STATE_FS_UUID="$(
        /usr/bin/python3 - "${PARTITIONS_TEMPLATE}" "${PARTITIONS_FILE}" "${DISK_UUID_SEED}" <<'PY'
import hashlib
import re
import sys

template_path, out_path, seed = sys.argv[1:4]


def derive_uuid(role: str) -> str:
    h = bytearray(hashlib.sha256(f"ibitus-disk-uuid-v1\0{seed}\0{role}".encode("utf-8")).digest()[:16])
    h[6] = (h[6] & 0x0F) | 0x40
    h[8] = (h[8] & 0x3F) | 0x80
    hx = h.hex()
    return f"{hx[0:8]}-{hx[8:12]}-{hx[12:16]}-{hx[16:20]}-{hx[20:32]}"


uuid_re = re.compile(r"\buuid=[0-9A-Fa-f-]{36}\b")
name_re = re.compile(r'name="([^"]+)"')
lines_out = []
with open(template_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.rstrip("\n")
        if line.startswith("label-id:"):
            lines_out.append(f"label-id: {derive_uuid('label-id')}")
            continue
        m_name = name_re.search(line)
        if m_name and uuid_re.search(line):
            lines_out.append(uuid_re.sub(f"uuid={derive_uuid(m_name.group(1))}", line))
            continue
        lines_out.append(line)

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines_out) + "\n")

print(derive_uuid("state-fs"))
PY
    )"
fi

DATA_BLOCKS=0
NUM_SECTORS=0
HASH_START_BLOCK=0
ROOT_HASH=""
SALT=""
ROOT_A_UUID=""
VERITY_A_UUID=""
ROOT_B_UUID=""
VERITY_B_UUID=""

eval "$(
    /usr/bin/python3 - "${VERITY_ENV}" "${EXTRA_CMDLINE}" "${PARTITIONS_FILE}" <<'PY'
import re
import shlex
import sys

verity_path, extra_cmdline, partitions_path = sys.argv[1:4]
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

# Strict normalized allowlist matching Linux kernel/params.c ('-' and '_' equivalence).
for bad_ch in ("\n", "\r", "\x00", "'", '"', "`", "$", ";", "|", "&", ">", "<", "\\"):
    if bad_ch in extra_cmdline:
        raise SystemExit(f"ERROR: forbidden shell character {bad_ch!r} in --extra-cmdline")

allowlist = {
    "console": re.compile(r"^[A-Za-z0-9,._:/-]+$"),
    "ip": re.compile(r"^[A-Za-z0-9.:,/_-]+$"),
    "loglevel": re.compile(r"^[0-7]$"),
}
for tok in extra_cmdline.split():
    if "=" not in tok:
        raise SystemExit(f"ERROR: bare flag {tok!r} disallowed in --extra-cmdline (only console=, ip=, loglevel=)")
    raw_key, val = tok.split("=", 1)
    norm_key = raw_key.lower().replace("-", "_")
    pat = allowlist.get(norm_key)
    if pat is None:
        raise SystemExit(f"ERROR: disallowed kernel parameter {raw_key!r} in --extra-cmdline (allowed: console, ip, loglevel)")
    if not val or not pat.fullmatch(val):
        raise SystemExit(f"ERROR: invalid value {val!r} for allowed parameter {raw_key!r} in --extra-cmdline")

uuid_re = re.compile(r"\buuid=([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\b")
part_uuids = {}
with open(partitions_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        for env_name, label in [
            ("ROOT_A_UUID", "root-a"),
            ("VERITY_A_UUID", "verity-a"),
            ("ROOT_B_UUID", "root-b"),
            ("VERITY_B_UUID", "verity-b"),
        ]:
            if f'name="{label}"' in line:
                m = uuid_re.search(line)
                if not m:
                    raise SystemExit(f"ERROR: partition '{label}' missing uuid= in {partitions_path}")
                part_uuids[env_name] = m.group(1).lower()

for env_name in ("ROOT_A_UUID", "VERITY_A_UUID", "ROOT_B_UUID", "VERITY_B_UUID"):
    if env_name not in part_uuids:
        raise SystemExit(f"ERROR: missing deterministic UUID for {env_name} in {partitions_path}")
    parsed[env_name] = part_uuids[env_name]

for k, v in sorted(parsed.items()):
    print(f"{k}={shlex.quote(v)}")
PY
)"

BASE_CMDLINE="$(grep -vE '^[[:space:]]*(#|$)' "${CMDLINE_FILE}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"

OUT_STAGE="${WORK_DIR}/out-stage"
mkdir -p "${OUT_STAGE}"
OS_RELEASE_TMP="${WORK_DIR}/os-release"
UKI_OUT_A="${OUT_STAGE}/ibitus-slot-a.efi"
UKI_OUT_B="${OUT_STAGE}/ibitus-slot-b.efi"
BOOT_SIGNED="${WORK_DIR}/systemd-bootx64.signed.efi"
ESP_IMG="${WORK_DIR}/esp.img"
ESP_STAGE="${WORK_DIR}/esp-stage"
DISK_IMG="${OUT_STAGE}/ibitus-disk.img"

cat > "${OS_RELEASE_TMP}" <<EOF
NAME="IbitusOS"
ID=ibitusos
VERSION_ID="${OS_VERSION}"
PRETTY_NAME="IbitusOS ${OS_VERSION}"
EOF

sign_pe_deterministic() {
    local in_efi="$1"
    local out_efi="$2"
    local p7_name
    p7_name="$(basename "${out_efi}")"
    local p7_tmp="${WORK_DIR}/${p7_name}.p7"

    /usr/bin/python3 - "${in_efi}" "${SOURCE_DATE_EPOCH}" <<'PY'
import sys
import pefile

efi_path, epoch = sys.argv[1], int(sys.argv[2]) & 0xFFFFFFFF
pe = pefile.PE(efi_path)
pe.FILE_HEADER.TimeDateStamp = epoch
pe.OPTIONAL_HEADER.CheckSum = pe.generate_checksum()
pe.write(efi_path)
pe.close()
PY

    /usr/bin/python3 - "${in_efi}" "${UEFI_KEY}" "${UEFI_CERT}" "${p7_tmp}" "${SOURCE_DATE_EPOCH}" <<'PY'
import datetime
import hashlib
import os
import subprocess
import sys
import tempfile

efi_path, key_path, cert_path, out_p7, epoch_s = sys.argv[1:6]
epoch = int(epoch_s)


def der_len(n: int) -> bytes:
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der_tlv(tag: int, body: bytes) -> bytes:
    return bytes([tag]) + der_len(len(body)) + body


def read_tlv(buf: bytes, off: int) -> tuple[int, int, int, int]:
    if off < 0 or off + 2 > len(buf):
        raise SystemExit(f"ERROR: truncated DER TLV header at offset {off} (len={len(buf)})")
    tag = buf[off]
    l0 = buf[off + 1]
    if l0 < 0x80:
        hlen, length = 2, l0
    else:
        nb = l0 & 0x7F
        if nb == 0 or nb > 4 or off + 2 + nb > len(buf):
            raise SystemExit(f"ERROR: invalid DER TLV length bytes ({nb}) at offset {off}")
        hlen = 2 + nb
        length = int.from_bytes(buf[off + 2 : off + hlen], "big")
    val_off = off + hlen
    end = val_off + length
    if end > len(buf):
        raise SystemExit(f"ERROR: truncated DER TLV body at offset {off} (end={end}, len={len(buf)})")
    return tag, val_off, length, end


key_info = subprocess.check_output(
    ["openssl", "pkey", "-in", key_path, "-text", "-noout"],
    stderr=subprocess.DEVNULL,
    text=True,
)
is_ecdsa = False
if "modulus:" in key_info or "RSA Private-Key" in key_info:
    sig_alg_der = der_tlv(0x30, bytes.fromhex("06092a864886f70d010101") + b"\x05\x00")
elif "ASN1 OID:" in key_info or "NIST CURVE:" in key_info or "EC Private-Key" in key_info:
    sig_alg_der = der_tlv(0x30, bytes.fromhex("06082a8648ce3d040302"))
    is_ecdsa = True
else:
    raise SystemExit("ERROR: unsupported UEFI signing key algorithm (only RSA and ECDSA are supported)")

raw_fd, raw_tmp = tempfile.mkstemp(prefix="ibitus-sbsign-", suffix=".p7")
os.close(raw_fd)
try:
    subprocess.run(
        ["sbsign", "--detached", "--key", key_path, "--cert", cert_path, "--output", raw_tmp, efi_path],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    with open(raw_tmp, "rb") as fh:
        raw_p7 = fh.read()
finally:
    if os.path.exists(raw_tmp):
        os.unlink(raw_tmp)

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
oid_content_type = bytes.fromhex("06092a864886f70d010903")
oid_signing_time = bytes.fromhex("06092a864886f70d010905")
oid_msg_digest = bytes.fromhex("06092a864886f70d010904")
oid_spc_indirect = bytes.fromhex("060a2b060104018237020104")

alg_sha256 = der_tlv(0x30, oid_sha256 + b"\x05\x00")

dt = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc)
if 1950 <= dt.year <= 2049:
    time_der = der_tlv(0x17, dt.strftime("%y%m%d%H%M%SZ").encode("ascii"))
else:
    time_der = der_tlv(0x18, dt.strftime("%Y%m%d%H%M%SZ").encode("ascii"))

attr_ct = der_tlv(0x30, oid_content_type + der_tlv(0x31, oid_spc_indirect))
attr_st = der_tlv(0x30, oid_signing_time + der_tlv(0x31, time_der))
attr_md = der_tlv(0x30, oid_msg_digest + der_tlv(0x31, der_tlv(0x04, spc_digest)))
attrs_sorted = b"".join(sorted([attr_ct, attr_st, attr_md]))

sign_cmd = ["openssl", "dgst", "-sha256"]
if is_ecdsa:
    # RFC 6979 deterministic nonce eliminates randomness in ECDSA PE/Authenticode signatures.
    sign_cmd.extend(["-sigopt", "nonce-type:1"])
sign_cmd.extend(["-sign", key_path])
sig_bytes = subprocess.run(
    sign_cmd,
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
    + sig_alg_der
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

    cp -f "${in_efi}" "${out_efi}"
    sbattach --attach "${p7_tmp}" "${out_efi}"
    rm -f "${p7_tmp}"
    sbverify --cert "${UEFI_CERT}" "${out_efi}"
}

build_and_verify_slot_uki() {
    local slot="$1"
    local root_uuid="$2"
    local verity_uuid="$3"
    local uki_out="$4"
    local cmdline_tmp="${WORK_DIR}/uki-cmdline-${slot}.txt"
    local uki_raw="${WORK_DIR}/ibitus-slot-${slot}.unsigned.efi"

    local dm_waitfor="PARTUUID=${root_uuid},PARTUUID=${verity_uuid}"
    local dm_table="verity-root,,,ro, 0 ${NUM_SECTORS} verity 1 PARTUUID=${root_uuid} PARTUUID=${verity_uuid} 4096 4096 ${DATA_BLOCKS} ${HASH_START_BLOCK} sha256 ${ROOT_HASH} ${SALT} 1 restart_on_corruption"
    local full_cmdline="${BASE_CMDLINE} init=/usr/libexec/ibitus/ipisd dm-mod.waitfor=${dm_waitfor} dm-mod.create=\"${dm_table}\" root=/dev/dm-0 rootfstype=erofs rootwait ibitus.slot=${slot}"
    if [ -n "${EXTRA_CMDLINE}" ]; then
        full_cmdline="${full_cmdline} ${EXTRA_CMDLINE}"
    fi
    if [ "${PROD_PROFILE}" -eq 1 ]; then
        full_cmdline="${full_cmdline} -- --require-luks2 --require-watchdog"
    fi

    rm -f "${uki_raw}" "${uki_out}"
    printf '%s\n' "${full_cmdline}" > "${cmdline_tmp}"

    echo "==> Building signed Slot ${slot^^} UKI (${uki_out})"
    /usr/bin/python3 /usr/bin/ukify build \
        --linux="${KERNEL}" \
        --cmdline="@${cmdline_tmp}" \
        --os-release="@${OS_RELEASE_TMP}" \
        --stub="${EFI_STUB}" \
        --output="${uki_raw}"

    sign_pe_deterministic "${uki_raw}" "${uki_out}"
    rm -f "${uki_raw}"

    local inspected
    inspected="$(/usr/bin/python3 /usr/bin/ukify inspect "${uki_out}")"
    /usr/bin/python3 - "${inspected}" "${BASE_CMDLINE}" "${dm_waitfor}" "${root_uuid}" "${verity_uuid}" "${ROOT_HASH}" "${SALT}" "${slot}" "${PROD_PROFILE}" <<'PY'
import shlex
import sys

inspected, base_cmdline, expected_waitfor, root_uuid, verity_uuid, root_hash, salt, slot, prod_flag = sys.argv[1:10]
prod_profile = prod_flag == "1"

cmdline_text = None
lines = inspected.splitlines()
for idx, line in enumerate(lines):
    if line.strip() == ".cmdline:":
        for sub_idx in range(idx + 1, len(lines)):
            sub = lines[sub_idx]
            s = sub.strip()
            if s.startswith("text:"):
                inline = s[len("text:"):].strip()
                if inline:
                    cmdline_text = inline
                else:
                    text_indent = len(sub) - len(sub.lstrip())
                    parts = []
                    for cont in lines[sub_idx + 1 :]:
                        if not cont.strip():
                            continue
                        if len(cont) - len(cont.lstrip()) <= text_indent:
                            break
                        parts.append(cont.strip())
                    cmdline_text = " ".join(parts)
                break
            if s.startswith(".") and s.endswith(":"):
                break
        break

if not cmdline_text:
    raise SystemExit(f"ERROR: failed to extract .cmdline text from ukify inspect:\n{inspected}")

tokens = shlex.split(cmdline_text)
token_set = set(tokens)
required_tokens = set(base_cmdline.split()) | {
    "init=/usr/libexec/ibitus/ipisd",
    "root=/dev/dm-0",
    "rootfstype=erofs",
    "rootwait",
    f"ibitus.slot={slot}",
}
missing = sorted(required_tokens - token_set)
if missing:
    raise SystemExit(f"ERROR: UKI .cmdline missing required security token(s): {missing}")

norm_counts: dict[str, list[str]] = {}
for tok in tokens:
    if "=" in tok:
        k, v = tok.split("=", 1)
        nk = k.lower().replace("-", "_")
        norm_counts.setdefault(nk, []).append(v)

for nk, vals in norm_counts.items():
    if len(vals) > 1:
        raise SystemExit(f"ERROR: duplicate normalized kernel parameter '{nk}' in UKI .cmdline: {vals}")

forbidden_keys = {"selinux", "apparmor", "mitigations", "slub_debug", "nokaslr"}
bad = sorted(forbidden_keys & set(norm_counts))
if bad:
    raise SystemExit(f"ERROR: forbidden override parameter(s) in UKI .cmdline: {bad}")

waitfors = norm_counts.get("dm_mod.waitfor", [])
if waitfors != [expected_waitfor]:
    raise SystemExit(f"ERROR: expected dm-mod.waitfor={expected_waitfor!r}, got {waitfors!r}")

creates = norm_counts.get("dm_mod.create", [])
if len(creates) != 1:
    raise SystemExit(f"ERROR: expected exactly 1 dm-mod.create parameter, got {creates!r}")
ct = creates[0]
for needle in (
    "verity-root,,,ro,",
    f"PARTUUID={root_uuid}",
    f"PARTUUID={verity_uuid}",
    root_hash,
    salt,
    "restart_on_corruption",
):
    if needle not in ct:
        raise SystemExit(f"ERROR: UKI dm-mod.create missing {needle!r}: {ct!r}")

if prod_profile:
    if "--" not in tokens:
        raise SystemExit(f"ERROR: --prod-profile UKI missing '--' init arg separator: {tokens!r}")
    sep_idx = tokens.index("--")
    init_args = tokens[sep_idx + 1 :]
    for req_flag in ("--require-luks2", "--require-watchdog"):
        if req_flag not in init_args:
            raise SystemExit(f"ERROR: --prod-profile UKI missing '{req_flag}' after '--': {init_args!r}")
    if "--allow-ephemeral-state" in init_args:
        raise SystemExit(f"ERROR: --prod-profile UKI must not contain '--allow-ephemeral-state': {init_args!r}")
PY
}

build_and_verify_slot_uki "a" "${ROOT_A_UUID}" "${VERITY_A_UUID}" "${UKI_OUT_A}"
build_and_verify_slot_uki "b" "${ROOT_B_UUID}" "${VERITY_B_UUID}" "${UKI_OUT_B}"

echo "==> Deterministically signing systemd-boot (${SYSTEMD_BOOT_EFI})"
cp -f "${SYSTEMD_BOOT_EFI}" "${BOOT_SIGNED}.unsigned"
sign_pe_deterministic "${BOOT_SIGNED}.unsigned" "${BOOT_SIGNED}"
rm -f "${BOOT_SIGNED}.unsigned"

echo "==> Partitioning ${DISK_SIZE_GIB} GiB sparse GPT disk (${DISK_IMG})"
rm -f "${DISK_IMG}"
truncate -s "${DISK_SIZE_GIB}G" "${DISK_IMG}"
sfdisk "${DISK_IMG}" < "${PARTITIONS_FILE}" >/dev/null

ESP_START=0
ESP_SECTORS=0
ROOT_A_START=0
ROOT_A_SECTORS=0
VERITY_A_START=0
VERITY_A_SECTORS=0
ROOT_B_START=0
ROOT_B_SECTORS=0
VERITY_B_START=0
VERITY_B_SECTORS=0
STATE_START=0
STATE_SECTORS=0
eval "$(
    sfdisk --json "${DISK_IMG}" | /usr/bin/python3 -c '
import json, sys
data = json.load(sys.stdin)
parts = {p["name"]: p for p in data["partitiontable"]["partitions"] if "name" in p}
for key, label in [
    ("ESP", "ESP"),
    ("ROOT_A", "root-a"),
    ("VERITY_A", "verity-a"),
    ("ROOT_B", "root-b"),
    ("VERITY_B", "verity-b"),
    ("STATE", "state"),
]:
    p = parts[label]
    start = int(p["start"])
    size = int(p["size"])
    print(f"{key}_START={start}")
    print(f"{key}_SECTORS={size}")
'
)"

erofs_bytes="$(stat -c '%s' "${EROFS}")"
verity_bytes="$(stat -c '%s' "${VERITY}")"
STATE_BYTES=$((STATE_SECTORS * 512))
MIN_STATE_BYTES=$((3 * 1024 * 1024 * 1024))
if [ "${erofs_bytes}" -gt $((ROOT_A_SECTORS * 512)) ]; then
    echo "ERROR: EROFS image (${erofs_bytes} B) exceeds root-a partition ($((ROOT_A_SECTORS * 512)) B)" >&2
    exit 1
fi
if [ "${erofs_bytes}" -gt $((ROOT_B_SECTORS * 512)) ]; then
    echo "ERROR: EROFS image (${erofs_bytes} B) exceeds root-b partition ($((ROOT_B_SECTORS * 512)) B)" >&2
    exit 1
fi
if [ "${verity_bytes}" -gt $((VERITY_A_SECTORS * 512)) ] || [ "${verity_bytes}" -gt $((VERITY_B_SECTORS * 512)) ]; then
    echo "ERROR: verity hash tree (${verity_bytes} B) exceeds verity partition size" >&2
    exit 1
fi
if [ "${STATE_BYTES}" -lt "${MIN_STATE_BYTES}" ]; then
    echo "ERROR: state partition (${STATE_BYTES} B) smaller than required 3 GiB floor" >&2
    exit 1
fi

echo "==> Building deterministic FAT32 ESP with systemd-boot + Slot A/B UKIs (${ESP_SECTORS} sectors)"
rm -rf "${ESP_STAGE}" "${ESP_IMG}"
mkdir -p "${ESP_STAGE}/EFI/BOOT" "${ESP_STAGE}/EFI/systemd" "${ESP_STAGE}/EFI/Linux" "${ESP_STAGE}/loader"
cp -f "${BOOT_SIGNED}" "${ESP_STAGE}/EFI/BOOT/BOOTX64.EFI"
cp -f "${BOOT_SIGNED}" "${ESP_STAGE}/EFI/systemd/systemd-bootx64.efi"
cp -f "${UKI_OUT_A}" "${ESP_STAGE}/EFI/Linux/ibitus-slot-a.efi"
if [ "${SLOT_B_TRIES}" -gt 0 ]; then
    cp -f "${UKI_OUT_B}" "${ESP_STAGE}/EFI/Linux/ibitus-slot-b+${SLOT_B_TRIES}.efi"
fi
cat > "${ESP_STAGE}/loader/loader.conf" <<'EOF'
default ibitus-slot-*.efi
timeout 0
editor no
console-mode keep
EOF
if [ -n "${DAY0_SEED}" ]; then
    if [ -L "${DAY0_SEED}" ] || [ ! -f "${DAY0_SEED}" ]; then
        echo "ERROR: --day0-seed must be a regular non-symlink file: '${DAY0_SEED}'" >&2
        exit 1
    fi
    seed_size="$(stat -c '%s' "${DAY0_SEED}")"
    if [ "${seed_size}" -eq 0 ] || [ "${seed_size}" -gt 65536 ]; then
        echo "ERROR: --day0-seed size (${seed_size} B) must be within 1..=65536 bytes" >&2
        exit 1
    fi
    mkdir -p "${ESP_STAGE}/EFI/ibitus"
    install -m 0444 "${DAY0_SEED}" "${ESP_STAGE}/EFI/ibitus/day0-seed.json"
fi
if [ -n "${PCR_POLICY}" ]; then
    if [ -L "${PCR_POLICY}" ] || [ ! -f "${PCR_POLICY}" ]; then
        echo "ERROR: --pcr-policy must be a regular non-symlink file: '${PCR_POLICY}'" >&2
        exit 1
    fi
    pol_size="$(stat -c '%s' "${PCR_POLICY}")"
    if [ "${pol_size}" -eq 0 ] || [ "${pol_size}" -gt 65536 ]; then
        echo "ERROR: --pcr-policy size (${pol_size} B) must be within 1..=65536 bytes" >&2
        exit 1
    fi
    mkdir -p "${ESP_STAGE}/EFI/ibitus"
    install -m 0644 "${PCR_POLICY}" "${ESP_STAGE}/EFI/ibitus/pcr-policy.json"
fi
find "${ESP_STAGE}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

truncate -s $((ESP_SECTORS * 512)) "${ESP_IMG}"
mkfs.vfat -F 32 --invariant -i 49424954 -n "IBITUSESP" "${ESP_IMG}" >/dev/null
# Create directories and copy files in deterministic LC_ALL=C sorted order.
while IFS= read -r rel_dir; do
    mmd -i "${ESP_IMG}" "::/${rel_dir}"
done < <(cd "${ESP_STAGE}" && find . -mindepth 1 -type d | sed 's|^\./||' | LC_ALL=C sort)
while IFS= read -r rel_file; do
    mcopy -m -i "${ESP_IMG}" "${ESP_STAGE}/${rel_file}" "::/${rel_file}"
done < <(cd "${ESP_STAGE}" && find . -mindepth 1 -type f | sed 's|^\./||' | LC_ALL=C sort)
rm -rf "${ESP_STAGE}" "${BOOT_SIGNED}"

dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
dd if="${EROFS}" of="${DISK_IMG}" bs=512 seek="${ROOT_A_START}" conv=notrunc status=none
dd if="${VERITY}" of="${DISK_IMG}" bs=512 seek="${VERITY_A_START}" conv=notrunc status=none
dd if="${EROFS}" of="${DISK_IMG}" bs=512 seek="${ROOT_B_START}" conv=notrunc status=none
dd if="${VERITY}" of="${DISK_IMG}" bs=512 seek="${VERITY_B_START}" conv=notrunc status=none

if [ -n "${LUKS_KEYFILE}" ]; then
    CRYPTSETUP_BIN="${CRYPTSETUP_BIN:-$(command -v cryptsetup || echo /usr/sbin/cryptsetup)}"
    if [ ! -x "${CRYPTSETUP_BIN}" ]; then
        echo "ERROR: cryptsetup not found (${CRYPTSETUP_BIN})" >&2
        exit 1
    fi
    STATE_IMG="${WORK_DIR}/state.luks2"
    rm -f "${STATE_IMG}"
    truncate -s "${STATE_BYTES}" "${STATE_IMG}"
    "${CRYPTSETUP_BIN}" luksFormat \
        --type luks2 \
        --batch-mode \
        --cipher aes-xts-plain64 \
        --key-size 512 \
        --hash sha256 \
        --pbkdf pbkdf2 \
        --pbkdf-force-iterations 1000 \
        --uuid "${STATE_FS_UUID}" \
        --label ibitus-state \
        --key-file "${LUKS_KEYFILE_ABS}" \
        "${STATE_IMG}" >/dev/null
    luks_dump="$("${CRYPTSETUP_BIN}" luksDump "${STATE_IMG}")"
    if ! grep -q "Version:.*2" <<< "${luks_dump}" \
        || ! grep -q "aes-xts-plain64" <<< "${luks_dump}" \
        || ! grep -q "${STATE_FS_UUID}" <<< "${luks_dump}"; then
        echo "ERROR: LUKS2 header verification failed after luksFormat" >&2
        exit 1
    fi
    ibitus_write_sparse_partition "${STATE_IMG}" "${DISK_IMG}" "${STATE_START}"
    echo "Formatted verified LUKS2 state header on GPT partition 6 (${STATE_BYTES} B, aes-xts-plain64 512-bit)"
elif [ "${FORMAT_STATE}" -eq 1 ]; then
    MKFS_EXT4="${MKFS_EXT4_BIN:-$(command -v mkfs.ext4 || echo /usr/sbin/mkfs.ext4)}"
    if [ ! -x "${MKFS_EXT4}" ]; then
        echo "ERROR: mkfs.ext4 not found (${MKFS_EXT4})" >&2
        exit 1
    fi
    STATE_SEED="${WORK_DIR}/state-seed"
    STATE_IMG="${WORK_DIR}/state.ext4"
    rm -rf "${STATE_SEED}" "${STATE_IMG}"
    mkdir -p "${STATE_SEED}"
    if [ -n "${STATE_SEED_DIR}" ]; then
        if [ ! -d "${STATE_SEED_DIR}" ]; then
            echo "ERROR: --state-seed-dir '${STATE_SEED_DIR}' does not exist or is not a directory" >&2
            exit 1
        fi
        cp -a --no-preserve=ownership "${STATE_SEED_DIR}/." "${STATE_SEED}/"
    fi
    chmod -R u-s,g-s,go-w "${STATE_SEED}"
    find "${STATE_SEED}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
    truncate -s "${STATE_BYTES}" "${STATE_IMG}"
    E2FSPROGS_FAKE_TIME="${SOURCE_DATE_EPOCH}" "${MKFS_EXT4}" -q -F \
        -U "${STATE_FS_UUID}" \
        -E "hash_seed=${STATE_FS_UUID},root_owner=0:0" \
        -O ^orphan_file,^metadata_csum_seed \
        -L "ibitus-state" \
        -d "${STATE_SEED}" \
        "${STATE_IMG}" >/dev/null
    ibitus_write_sparse_partition "${STATE_IMG}" "${DISK_IMG}" "${STATE_START}"
    echo "Formatted deterministic full-partition ext4 state on GPT partition 6 (${STATE_BYTES} B)"
fi

mkdir -p "${OUT_DIR}"
mv -f "${UKI_OUT_A}" "${OUT_DIR}/ibitus-slot-a.efi"
mv -f "${UKI_OUT_B}" "${OUT_DIR}/ibitus-slot-b.efi"
mv -f "${DISK_IMG}" "${OUT_DIR}/ibitus-disk.img"
echo "Assembled signed systemd-boot + Slot A/B UKI + GPT A/B disk image: ${OUT_DIR}/ibitus-disk.img"
