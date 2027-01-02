#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds deterministic UEFI-bootable ISO 9660 + El Torito installer media and iPXE bundle
# with zero dependency on xorriso/mkisofs (pure Python stdlib + mtools + ukify + sbsign;
# fike/monangar#12).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=0
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
LUKS_ITERATIONS=100000
KERNEL=""
INSTALLER_BIN=""
PARTPROBE_BIN=""
EROFS=""
VERITY=""
VERITY_ENV=""
STATE_EXT4=""
PCR_POLICY=""
DAY0_SEED=""
SLOT_A_UKI=""
SLOT_B_UKI=""
UEFI_KEY=""
UEFI_CERT=""
EXTRA_CMDLINE=""
OS_VERSION="0.3.0"
EFI_NAME="ibitus-installer.efi"
OUT_DIR="${REPO_ROOT}/out/installer"
EFI_STUB="${IBITUS_EFI_STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"
SYSTEMD_BOOT_EFI="${IBITUS_SYSTEMD_BOOT_EFI:-/usr/lib/systemd/boot/efi/systemd-bootx64.efi}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] --kernel PATH --installer-bin PATH --partprobe-bin PATH \\
           --erofs PATH --verity PATH --verity-env PATH --state-ext4 PATH --pcr-policy PATH \\
           --slot-a-uki PATH --slot-b-uki PATH --uefi-key PATH --uefi-cert PATH \\
           [--day0-seed PATH] [--luks-iterations N] [--extra-cmdline STR] \\
           [--os-version X.Y.Z] [--efi-name NAME] [--out-dir DIR] [--source-date-epoch SECS]

Produces deterministic UEFI-bootable ibitus-installer.iso (ECMA-119 + El Torito EFI,
no xorriso required), signed installer UKI (default ibitus-installer.efi), ibitus-installer.ipxe, and SHA256SUMS.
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
        --dry-run) DRY_RUN=1; shift ;;
        --kernel) require_arg "$@"; KERNEL="$2"; shift 2 ;;
        --installer-bin) require_arg "$@"; INSTALLER_BIN="$2"; shift 2 ;;
        --partprobe-bin) require_arg "$@"; PARTPROBE_BIN="$2"; shift 2 ;;
        --erofs) require_arg "$@"; EROFS="$2"; shift 2 ;;
        --verity) require_arg "$@"; VERITY="$2"; shift 2 ;;
        --verity-env) require_arg "$@"; VERITY_ENV="$2"; shift 2 ;;
        --state-ext4) require_arg "$@"; STATE_EXT4="$2"; shift 2 ;;
        --pcr-policy) require_arg "$@"; PCR_POLICY="$2"; shift 2 ;;
        --day0-seed) require_arg "$@"; DAY0_SEED="$2"; shift 2 ;;
        --slot-a-uki) require_arg "$@"; SLOT_A_UKI="$2"; shift 2 ;;
        --slot-b-uki) require_arg "$@"; SLOT_B_UKI="$2"; shift 2 ;;
        --uefi-key) require_arg "$@"; UEFI_KEY="$2"; shift 2 ;;
        --uefi-cert) require_arg "$@"; UEFI_CERT="$2"; shift 2 ;;
        --luks-iterations) require_arg "$@"; LUKS_ITERATIONS="$2"; shift 2 ;;
        --extra-cmdline)
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --extra-cmdline requires an argument" >&2
                exit 2
            fi
            EXTRA_CMDLINE="$2"
            shift 2
            ;;
        --os-version) require_arg "$@"; OS_VERSION="$2"; shift 2 ;;
        --efi-name) require_arg "$@"; EFI_NAME="$2"; shift 2 ;;
        --out-dir) require_arg "$@"; OUT_DIR="$2"; shift 2 ;;
        --source-date-epoch) require_arg "$@"; SOURCE_DATE_EPOCH="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown option '$1'" >&2; usage >&2; exit 2 ;;
    esac
done

if ! ibitus_validate_safe_dir "--out-dir" "${OUT_DIR}" "${REPO_ROOT}" --allow-tmp; then
    exit 2
fi
if ! ibitus_validate_semver_version "--os-version" "${OS_VERSION}" '^[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$'; then
    exit 2
fi
if ! [[ "${EFI_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "${EFI_NAME}" == *..* ]]; then
    echo "ERROR: invalid --efi-name '${EFI_NAME}' (expected safe filename matching ^[A-Za-z0-9._-]+$)" >&2
    exit 2
fi
if ! [[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: invalid --source-date-epoch '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi
if ! [[ "${LUKS_ITERATIONS}" =~ ^[0-9]+$ ]] || [ "${LUKS_ITERATIONS}" -lt 1000 ]; then
    echo "ERROR: --luks-iterations must be an integer >= 1000, got '${LUKS_ITERATIONS}'" >&2
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would pack deterministic target esp.fat (64 MiB FAT32) + install-manifest.json (os-version=${OS_VERSION})"
    echo "[dry-run] Would build deterministic SVR4 newc cpio initrd.cpio.zst (/init=ibitus-install, ibitus-partprobe, /payload/*)"
    echo "[dry-run] Would build & deterministically sign ${OUT_DIR}/${EFI_NAME} via ukify + sbattach + sbverify"
    echo "[dry-run] Would build deterministic UEFI-bootable ${OUT_DIR}/ibitus-installer.iso (pure Python ECMA-119 + El Torito EFI)"
    echo "[dry-run] Would emit ${OUT_DIR}/ibitus-installer.ipxe and ${OUT_DIR}/SHA256SUMS"
    exit 0
fi

for var_name in KERNEL INSTALLER_BIN PARTPROBE_BIN EROFS VERITY VERITY_ENV STATE_EXT4 PCR_POLICY SLOT_A_UKI SLOT_B_UKI UEFI_KEY UEFI_CERT; do
    if [ -z "${!var_name}" ] || [ ! -f "${!var_name}" ]; then
        echo "ERROR: missing required file for ${var_name}: '${!var_name}'" >&2
        exit 1
    fi
done
if [ -n "${DAY0_SEED}" ] && [ ! -f "${DAY0_SEED}" ]; then
    echo "ERROR: missing --day0-seed file '${DAY0_SEED}'" >&2
    exit 1
fi
for req in python3 zstd truncate mkfs.vfat mmd mcopy sbsign sbattach sbverify openssl sha256sum; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done
if [ ! -x /usr/bin/ukify ] || [ ! -f "${EFI_STUB}" ] || [ ! -f "${SYSTEMD_BOOT_EFI}" ]; then
    echo "ERROR: ukify, EFI stub, or systemd-boot binary missing" >&2
    exit 1
fi

export SOURCE_DATE_EPOCH
export TZ=UTC
export LC_ALL=C

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

# Validate --verity-env contains a valid 64-hex ROOT_HASH before packing media.
grep -qE '^ROOT_HASH=[0-9a-f]{64}$' "${VERITY_ENV}" || {
    echo "ERROR: ${VERITY_ENV} missing valid 64-hex ROOT_HASH=" >&2
    exit 1
}

# Validate --extra-cmdline against strict allowlist matching build-uki-disk.sh.
python3 - "${EXTRA_CMDLINE}" <<'PY'
import re, sys
extra = sys.argv[1]
for bad_ch in ("\n", "\r", "\x00", "'", '"', "`", "$", ";", "|", "&", ">", "<", "\\"):
    if bad_ch in extra:
        raise SystemExit(f"ERROR: forbidden character {bad_ch!r} in --extra-cmdline")
allowlist = {
    "console": re.compile(r"^[A-Za-z0-9,._:/-]+$"),
    "ip": re.compile(r"^[A-Za-z0-9.:,/_-]+$"),
    "loglevel": re.compile(r"^[0-7]$"),
}
for tok in extra.split():
    if "=" not in tok:
        raise SystemExit(f"ERROR: bare flag {tok!r} disallowed in --extra-cmdline")
    raw_k, val = tok.split("=", 1)
    pat = allowlist.get(raw_k.lower().replace("-", "_"))
    if pat is None or not pat.fullmatch(val):
        raise SystemExit(f"ERROR: disallowed parameter {tok!r} in --extra-cmdline")
PY

sign_pe_deterministic() {
    local in_efi="$1"
    local out_efi="$2"
    local p7_base
    p7_base="$(basename "${out_efi}")"
    local p7_tmp="${WORK_DIR}/${p7_base}.p7"

    cp -f "${in_efi}" "${out_efi}"
    chmod u+w "${out_efi}"

    /usr/bin/python3 - "${out_efi}" "${SOURCE_DATE_EPOCH}" <<'PY'
import sys, pefile
efi_path, epoch = sys.argv[1], int(sys.argv[2]) & 0xFFFFFFFF
pe = pefile.PE(efi_path)
pe.FILE_HEADER.TimeDateStamp = epoch
pe.OPTIONAL_HEADER.CheckSum = pe.generate_checksum()
pe.write(efi_path)
pe.close()
PY

    /usr/bin/python3 - "${out_efi}" "${UEFI_KEY}" "${UEFI_CERT}" "${p7_tmp}" "${SOURCE_DATE_EPOCH}" <<'PY'
import datetime, hashlib, os, subprocess, sys, tempfile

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
    tag = buf[off]
    l0 = buf[off + 1]
    if l0 < 0x80:
        hlen, length = 2, l0
    else:
        nb = l0 & 0x7F
        hlen = 2 + nb
        length = int.from_bytes(buf[off + 2 : off + hlen], "big")
    val_off = off + hlen
    return tag, val_off, length, val_off + length

key_info = subprocess.check_output(
    ["openssl", "pkey", "-in", key_path, "-text", "-noout"],
    stderr=subprocess.DEVNULL,
    text=True,
)
is_ecdsa = False
if "modulus:" in key_info or "RSA Private-Key" in key_info:
    sig_alg_der = der_tlv(0x30, bytes.fromhex("06092a864886f70d010101") + b"\x05\x00")
else:
    sig_alg_der = der_tlv(0x30, bytes.fromhex("06082a8648ce3d040302"))
    is_ecdsa = True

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
time_der = (
    der_tlv(0x17, dt.strftime("%y%m%d%H%M%SZ").encode("ascii"))
    if 1950 <= dt.year <= 2049
    else der_tlv(0x18, dt.strftime("%Y%m%d%H%M%SZ").encode("ascii"))
)
attr_ct = der_tlv(0x30, oid_content_type + der_tlv(0x31, oid_spc_indirect))
attr_st = der_tlv(0x30, oid_signing_time + der_tlv(0x31, time_der))
attr_md = der_tlv(0x30, oid_msg_digest + der_tlv(0x31, der_tlv(0x04, spc_digest)))
attrs_sorted = b"".join(sorted([attr_ct, attr_st, attr_md]))

sign_cmd = ["openssl", "dgst", "-sha256"]
if is_ecdsa:
    sign_cmd.extend(["-sigopt", "nonce-type:1"])
sign_cmd.extend(["-sign", key_path])
sig_bytes = subprocess.run(sign_cmd, input=der_tlv(0x31, attrs_sorted), capture_output=True, check=True).stdout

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
    sbattach --attach "${p7_tmp}" "${out_efi}"
    rm -f "${p7_tmp}"
    sbverify --cert "${UEFI_CERT}" "${out_efi}"
}

echo "==> Step 1/5: Building deterministic target esp.fat (64 MiB FAT32)"
BOOT_SIGNED="${WORK_DIR}/systemd-bootx64.signed.efi"
sign_pe_deterministic "${SYSTEMD_BOOT_EFI}" "${BOOT_SIGNED}" >/dev/null
LOADER_CONF="${WORK_DIR}/loader.conf"
cat > "${LOADER_CONF}" <<'EOF'
default ibitus-slot-a.efi
timeout 0
console-mode keep
editor no
EOF
ESP_FAT="${WORK_DIR}/esp.fat"
# Size target esp.fat dynamically to fit Slot A + Slot B UKIs + systemd-boot + margin.
esp_mib="$(python3 - "${SLOT_A_UKI}" "${SLOT_B_UKI}" "${BOOT_SIGNED}" <<'PY'
import math, os, sys
total = sum(os.path.getsize(p) for p in sys.argv[1:]) + 16 * 1024 * 1024
print(max(64, math.ceil(total / (1024 * 1024))))
PY
)"
ESP_STAGE="${WORK_DIR}/esp-stage"
mkdir -p "${ESP_STAGE}/EFI/BOOT" "${ESP_STAGE}/EFI/Linux" "${ESP_STAGE}/EFI/ibitus" "${ESP_STAGE}/loader"
cp -f "${BOOT_SIGNED}" "${ESP_STAGE}/EFI/BOOT/BOOTX64.EFI"
cp -f "${LOADER_CONF}" "${ESP_STAGE}/loader/loader.conf"
cp -f "${SLOT_A_UKI}" "${ESP_STAGE}/EFI/Linux/ibitus-slot-a.efi"
cp -f "${SLOT_B_UKI}" "${ESP_STAGE}/EFI/Linux/ibitus-slot-b.efi"
cp -f "${PCR_POLICY}" "${ESP_STAGE}/EFI/ibitus/pcr-policy.json"
if [ -n "${DAY0_SEED}" ]; then
    cp -f "${DAY0_SEED}" "${ESP_STAGE}/EFI/ibitus/day0-seed.json"
fi
find "${ESP_STAGE}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
truncate -s "${esp_mib}M" "${ESP_FAT}"
mkfs.vfat -F 32 --invariant -i 1B17C0DE -n "IBITUSESP" "${ESP_FAT}" >/dev/null
while IFS= read -r rel_dir; do
    mmd -i "${ESP_FAT}" "::/${rel_dir}"
done < <(cd "${ESP_STAGE}" && find . -mindepth 1 -type d | sed 's|^\./||' | LC_ALL=C sort)
while IFS= read -r rel_file; do
    mcopy -m -i "${ESP_FAT}" "${ESP_STAGE}/${rel_file}" "::/${rel_file}"
done < <(cd "${ESP_STAGE}" && find . -mindepth 1 -type f | sed 's|^\./||' | LC_ALL=C sort)
rm -rf "${ESP_STAGE}"

echo "==> Step 2/5: Staging /payload and generating install-manifest.json"
INITRD_ROOT="${WORK_DIR}/initrd-root"
mkdir -p "${INITRD_ROOT}/proc" "${INITRD_ROOT}/sys" "${INITRD_ROOT}/dev" \
    "${INITRD_ROOT}/tmp" "${INITRD_ROOT}/mnt/esp" \
    "${INITRD_ROOT}/usr/sbin" "${INITRD_ROOT}/payload"
install -m 0755 "${INSTALLER_BIN}" "${INITRD_ROOT}/init"
install -m 0755 "${PARTPROBE_BIN}" "${INITRD_ROOT}/usr/sbin/ibitus-partprobe"
install -m 0644 "${ESP_FAT}" "${INITRD_ROOT}/payload/esp.fat"
install -m 0644 "${EROFS}" "${INITRD_ROOT}/payload/rootfs.erofs"
install -m 0644 "${VERITY}" "${INITRD_ROOT}/payload/rootfs.verity"
install -m 0644 "${STATE_EXT4}" "${INITRD_ROOT}/payload/state.ext4"
install -m 0644 "${PCR_POLICY}" "${INITRD_ROOT}/payload/pcr-policy.json"
if [ -n "${DAY0_SEED}" ]; then
    install -m 0644 "${DAY0_SEED}" "${INITRD_ROOT}/payload/day0-seed.json"
fi

python3 - "${INITRD_ROOT}/payload" "${LUKS_ITERATIONS}" "${DAY0_SEED}" <<'PY'
import hashlib, json, os, sys

payload_dir, iters_s, seed_arg = sys.argv[1:4]
def sha256_file(name: str) -> str:
    h = hashlib.sha256()
    with open(os.path.join(payload_dir, name), "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

manifest = {
    "schema_version": 1,
    "esp_img": "esp.fat",
    "esp_sha256": sha256_file("esp.fat"),
    "rootfs_img": "rootfs.erofs",
    "rootfs_sha256": sha256_file("rootfs.erofs"),
    "verity_img": "rootfs.verity",
    "verity_sha256": sha256_file("rootfs.verity"),
    "state_ext4_img": "state.ext4",
    "state_ext4_sha256": sha256_file("state.ext4"),
    "pcr_policy_json": "pcr-policy.json",
    "pcr_policy_sha256": sha256_file("pcr-policy.json"),
    "pinned_pcrs": [7, 12],
    "luks_pbkdf2_iterations": int(iters_s),
}
if seed_arg:
    manifest["day0_seed_json"] = "day0-seed.json"
    manifest["day0_seed_sha256"] = sha256_file("day0-seed.json")

with open(os.path.join(payload_dir, "install-manifest.json"), "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY

echo "==> Step 3/5: Packing deterministic SVR4 newc cpio initrd.cpio.zst"
INITRD_CPIO="${WORK_DIR}/initrd.cpio"
INITRD_ZST="${WORK_DIR}/initrd.cpio.zst"
python3 - "${INITRD_ROOT}" "${INITRD_CPIO}" "${SOURCE_DATE_EPOCH}" <<'PY'
import os, stat, sys

root, out_path, epoch_s = sys.argv[1:4]
epoch = int(epoch_s) & 0xFFFFFFFF

def pad4(n: int) -> bytes:
    rem = n % 4
    return b"" if rem == 0 else b"\x00" * (4 - rem)

entries = []
for cur, dirs, files in os.walk(root):
    dirs.sort()
    files.sort()
    for name in dirs + files:
        full = os.path.join(cur, name)
        rel = os.path.relpath(full, root).replace("\\", "/")
        entries.append((rel, full))
entries.sort(key=lambda t: t[0])

ino = 1
with open(out_path, "wb") as out:
    for rel, full in entries:
        st = os.lstat(full)
        is_dir = stat.S_ISDIR(st.st_mode)
        mode = (0o040755 if is_dir else (0o100755 if (st.st_mode & 0o111) else 0o100644))
        data = b"" if is_dir else open(full, "rb").read()
        name_b = rel.encode("utf-8") + b"\x00"
        hdr = (
            f"070701"
            f"{ino:08x}"
            f"{mode:08x}"
            f"{0:08x}"
            f"{0:08x}"
            f"{(2 if is_dir else 1):08x}"
            f"{epoch:08x}"
            f"{len(data):08x}"
            f"{0:08x}{0:08x}{0:08x}{0:08x}"
            f"{len(name_b):08x}"
            f"{0:08x}"
        ).encode("ascii")
        out.write(hdr)
        out.write(name_b)
        out.write(pad4(len(hdr) + len(name_b)))
        if data:
            out.write(data)
            out.write(pad4(len(data)))
        ino += 1
    trailer = b"TRAILER!!!\x00"
    hdr = (
        f"070701{ino:08x}{0:08x}{0:08x}{0:08x}{1:08x}{epoch:08x}"
        f"{0:08x}{0:08x}{0:08x}{0:08x}{0:08x}{len(trailer):08x}{0:08x}"
    ).encode("ascii")
    out.write(hdr)
    out.write(trailer)
    out.write(pad4(len(hdr) + len(trailer)))
PY
zstd -T1 -3 -q -f "${INITRD_CPIO}" -o "${INITRD_ZST}"
rm -f "${INITRD_CPIO}"

echo "==> Step 4/5: Building & deterministically signing ${EFI_NAME} UKI"
mkdir -p "${OUT_DIR}"
CMDLINE_FILE="${WORK_DIR}/installer-cmdline.txt"
FULL_CMDLINE="rdinit=/init quiet lockdown=integrity lsm=landlock,lockdown,yama,bpf oops=panic panic=10"
if [ -n "${EXTRA_CMDLINE}" ]; then
    FULL_CMDLINE="${FULL_CMDLINE} ${EXTRA_CMDLINE}"
fi
printf '%s\n' "${FULL_CMDLINE}" > "${CMDLINE_FILE}"
OS_REL="${WORK_DIR}/os-release"
cat > "${OS_REL}" <<EOF
NAME="IbitusOS Installer"
ID=ibitusos-installer
VERSION_ID="${OS_VERSION}"
PRETTY_NAME="IbitusOS Unattended Installer ${OS_VERSION}"
EOF
UKI_RAW="${WORK_DIR}/ibitus-installer.unsigned.efi"
OUT_UKI="${OUT_DIR}/${EFI_NAME}"
/usr/bin/python3 /usr/bin/ukify build \
    --linux="${KERNEL}" \
    --initrd="${INITRD_ZST}" \
    --cmdline="@${CMDLINE_FILE}" \
    --os-release="@${OS_REL}" \
    --stub="${EFI_STUB}" \
    --output="${UKI_RAW}"
sign_pe_deterministic "${UKI_RAW}" "${OUT_UKI}" >/dev/null
rm -f "${UKI_RAW}"

echo "==> Step 5/5: Building deterministic UEFI ISO 9660 + El Torito EFI and iPXE bundle"
EFI_BOOT_IMG="${WORK_DIR}/efiboot.img"
efi_mib="$(python3 - "${OUT_UKI}" <<'PY'
import math, os, sys
print(max(64, math.ceil((os.path.getsize(sys.argv[1]) + 8 * 1024 * 1024) / (1024 * 1024))))
PY
)"
EFIBOOT_STAGE="${WORK_DIR}/efiboot-stage"
mkdir -p "${EFIBOOT_STAGE}/EFI/BOOT"
cp -f "${OUT_UKI}" "${EFIBOOT_STAGE}/EFI/BOOT/BOOTX64.EFI"
find "${EFIBOOT_STAGE}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
truncate -s "${efi_mib}M" "${EFI_BOOT_IMG}"
mkfs.vfat -F 32 --invariant -i 1B17E001 -n "IBITUSINST" "${EFI_BOOT_IMG}" >/dev/null
while IFS= read -r rel_dir; do
    mmd -i "${EFI_BOOT_IMG}" "::/${rel_dir}"
done < <(cd "${EFIBOOT_STAGE}" && find . -mindepth 1 -type d | sed 's|^\./||' | LC_ALL=C sort)
while IFS= read -r rel_file; do
    mcopy -m -i "${EFI_BOOT_IMG}" "${EFIBOOT_STAGE}/${rel_file}" "::/${rel_file}"
done < <(cd "${EFIBOOT_STAGE}" && find . -mindepth 1 -type f | sed 's|^\./||' | LC_ALL=C sort)
rm -rf "${EFIBOOT_STAGE}"

OUT_ISO="${OUT_DIR}/ibitus-installer.iso"
python3 - "${EFI_BOOT_IMG}" "${OUT_ISO}" "${SOURCE_DATE_EPOCH}" <<'PY'
import datetime, math, os, struct, sys

efi_img_path, out_iso_path, epoch_s = sys.argv[1:4]
SEC = 2048
efi_bytes = open(efi_img_path, "rb").read()
pad_len = (-len(efi_bytes)) % SEC
if pad_len:
    efi_bytes += b"\x00" * pad_len
efi_sectors_iso = len(efi_bytes) // SEC
load_rba = 21
total_sectors = load_rba + efi_sectors_iso

dt = datetime.datetime.fromtimestamp(int(epoch_s), datetime.timezone.utc)
ts17 = dt.strftime("%Y%m%d%H%M%S00").encode("ascii") + b"\x00"
ts7 = bytes([dt.year - 1900, dt.month, dt.day, dt.hour, dt.minute, dt.second, 0])

def both16(v: int) -> bytes:
    return struct.pack("<H", v) + struct.pack(">H", v)

def both32(v: int) -> bytes:
    return struct.pack("<I", v) + struct.pack(">I", v)

def dir_record(extent_lba: int, data_len: int, flags: int, ident: bytes) -> bytes:
    rec = bytearray()
    rec.append(0)  # placeholder len
    rec.append(0)  # ext attr len
    rec.extend(both32(extent_lba))
    rec.extend(both32(data_len))
    rec.extend(ts7)
    rec.append(flags)
    rec.append(0)  # file unit size
    rec.append(0)  # interleave gap
    rec.extend(both16(1))  # vol seq num
    rec.append(len(ident))
    rec.extend(ident)
    if len(rec) % 2 == 1:
        rec.append(0)
    rec[0] = len(rec)
    return bytes(rec)

# LBA 19: minimal root directory ('.' and '..' only; firmware boots via El Torito ESP).
root_dir = bytearray(SEC)
dot = dir_record(19, SEC, 0x02, b"\x00")
dotdot = dir_record(19, SEC, 0x02, b"\x01")
root_dir[0:len(dot)] = dot
root_dir[len(dot):len(dot) + len(dotdot)] = dotdot

# LBA 16: Primary Volume Descriptor (ECMA-119).
pvd = bytearray(SEC)
pvd[0] = 0x01
pvd[1:6] = b"CD001"
pvd[6] = 0x01
pvd[8:40] = b"IBITUSOS".ljust(32, b" ")
pvd[40:72] = b"IBITUS_INSTALLER".ljust(32, b" ")
pvd[80:88] = both32(total_sectors)
pvd[120:124] = both16(1)
pvd[124:128] = both16(1)
pvd[128:132] = both16(SEC)
pvd[132:140] = both32(0)
pvd[156:190] = dot
pvd[813:830] = ts17
pvd[830:847] = ts17
pvd[847:864] = b"0000000000000000\x00"
pvd[864:881] = b"0000000000000000\x00"
pvd[881] = 0x01

# LBA 17: El Torito Boot Record Volume Descriptor pointing to Boot Catalog at LBA 20.
brvd = bytearray(SEC)
brvd[0] = 0x00
brvd[1:6] = b"CD001"
brvd[6] = 0x01
brvd[7:39] = b"EL TORITO SPECIFICATION".ljust(32, b"\x00")
brvd[71:75] = struct.pack("<I", 20)

# LBA 18: Volume Descriptor Set Terminator.
term = bytearray(SEC)
term[0] = 0xFF
term[1:6] = b"CD001"
term[6] = 0x01

# LBA 20: El Torito Boot Catalog (EFI Platform ID 0xEF, No Emulation, full image via sector_count=0).
catalog = bytearray(SEC)
val = bytearray(32)
val[0] = 0x01  # header ID
val[1] = 0xEF  # EFI platform
val[4:28] = b"IbitusOS Installer".ljust(24, b"\x00")
val[30] = 0x55
val[31] = 0xAA
words = struct.unpack("<16H", val)
checksum = (-sum(words)) & 0xFFFF
val[28:30] = struct.pack("<H", checksum)
catalog[0:32] = val

entry = bytearray(32)
entry[0] = 0x88  # bootable
entry[1] = 0x00  # no emulation
entry[2:4] = struct.pack("<H", 0)  # load segment (default)
entry[4] = 0x00  # system type
entry[6:8] = struct.pack("<H", 0)  # 0 => UEFI reads full FAT partition size from BPB
entry[8:12] = struct.pack("<I", load_rba)
catalog[32:64] = entry

with open(out_iso_path, "wb") as iso:
    iso.write(b"\x00" * (16 * SEC))
    iso.write(pvd)
    iso.write(brvd)
    iso.write(term)
    iso.write(root_dir)
    iso.write(catalog)
    iso.write(efi_bytes)
PY

OUT_IPXE="${OUT_DIR}/ibitus-installer.ipxe"
cat > "${OUT_IPXE}" <<EOF
#!ipxe
# SPDX-License-Identifier: Apache-2.0
# IbitusOS unattended bare-metal installer iPXE chain script (fike/monangar#12).
isset \${base-url} || set base-url https://boot.ibitus.internal/v${OS_VERSION}
echo Booting IbitusOS unattended installer from \${base-url}/${EFI_NAME}
chain --autofree \${base-url}/${EFI_NAME} || reboot
EOF

(
    cd "${OUT_DIR}"
    sha256sum "${EFI_NAME}" ibitus-installer.iso ibitus-installer.ipxe > SHA256SUMS
    sha256sum -c SHA256SUMS >/dev/null
)
echo "PASS: built installer media in ${OUT_DIR} (${EFI_NAME}, ibitus-installer.{iso,ipxe}, SHA256SUMS verified)"
