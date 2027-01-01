#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Generates non-snakeoil test PK/KEK/db Secure Boot keys and enrolls them into an EDK2
# OVMF_VARS_4M.custom.fd varstore (for production-profile QEMU/KVM E2E verification).
set -euo pipefail
umask 0077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=0
OUT_DIR=""
VARS_TEMPLATE="/usr/share/OVMF/OVMF_VARS_4M.fd"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] --out-dir DIR [--vars-template PATH]

Generates fresh RSA-2048 PK, KEK, and db Secure Boot keypairs and writes an EDK2
OVMF_VARS_4M.custom.fd image with authenticated variables enrolled (zero snakeoil keys).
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
        --out-dir)
            require_arg "$@"
            OUT_DIR="$2"
            shift 2
            ;;
        --vars-template)
            require_arg "$@"
            VARS_TEMPLATE="$2"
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

if [ -z "${OUT_DIR}" ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "[dry-run] Would generate fresh RSA-2048 PK, KEK, and db certificates (zero snakeoil) and enroll them into OVMF_VARS_4M.custom.fd from ${VARS_TEMPLATE}"
        exit 0
    fi
    echo "ERROR: --out-dir is required" >&2
    usage >&2
    exit 2
fi

if ! ibitus_validate_safe_dir "--out-dir" "${OUT_DIR}" "${REPO_ROOT}" --allow-tmp; then
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would generate fresh RSA-2048 PK, KEK, and db certificates in ${OUT_DIR} and enroll them into ${OUT_DIR}/OVMF_VARS_4M.custom.fd from ${VARS_TEMPLATE}"
    exit 0
fi

for req in openssl python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

if [ ! -f "${VARS_TEMPLATE}" ]; then
    echo "ERROR: OVMF vars template not found: ${VARS_TEMPLATE}" >&2
    exit 1
fi

mkdir -p "${OUT_DIR}"
chmod 700 "${OUT_DIR}"

for role in pk kek db; do
    role_upper="${role^^}"
    key="${OUT_DIR}/${role}.key"
    crt="${OUT_DIR}/${role}.crt"
    der="${OUT_DIR}/${role}.der"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${key}" 2>/dev/null
    chmod 600 "${key}"
    openssl req -new -x509 -sha256 -days 365 \
        -key "${key}" \
        -subj "/CN=IbitusOS Prod-Profile Test ${role_upper}" \
        -addext "basicConstraints = critical, CA:FALSE" \
        -addext "keyUsage = critical, digitalSignature" \
        -out "${crt}" 2>/dev/null
    chmod 644 "${crt}"
    openssl x509 -in "${crt}" -outform DER -out "${der}"
    chmod 644 "${der}"
done

OUT_VARS="${OUT_DIR}/OVMF_VARS_4M.custom.fd"
python3 - "${VARS_TEMPLATE}" "${OUT_DIR}/kek.der" "${OUT_DIR}/pk.der" "${OUT_DIR}/db.der" "${OUT_VARS}" <<'PY'
import struct
import sys
import uuid

template_path, kek_path, pk_path, db_path, out_path = sys.argv[1:6]

EFI_GLOBAL_VARIABLE = uuid.UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c")
EFI_IMAGE_SECURITY_DATABASE_GUID = uuid.UUID("d719b2cb-3d3a-4596-a3bc-dad00e67656f")
EFI_CERT_X509_GUID = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072")
OWNER_GUID = uuid.UUID("77fa9abd-0359-4d32-bd60-28f4e78f784b")

VAR_START_OFFSET = 0x64
VAR_HEADER_FMT = "<HBBIQ16sIII16s"
VAR_START_ID = 0x55AA
VAR_ACTIVE = 0x3F
ATTR_NV_BS_RT_TIME_AUTH = 0x27

with open(template_path, "rb") as fh:
    buf = bytearray(fh.read())

if len(buf) != 540_672:
    raise SystemExit(f"ERROR: unexpected OVMF_VARS size {len(buf)} (expected 540672)")
if buf[VAR_START_OFFSET : VAR_START_OFFSET + 2] != b"\xff\xff":
    raise SystemExit("ERROR: OVMF_VARS template already contains variables at offset 0x64")


def build_esl_x509(cert_der: bytes) -> bytes:
    sig_size = 16 + len(cert_der)
    list_size = 28 + sig_size
    return (
        struct.pack("<16sIII16s", EFI_CERT_X509_GUID.bytes_le, list_size, 0, sig_size, OWNER_GUID.bytes_le)
        + cert_der
    )


def build_auth_var(name: str, guid: uuid.UUID, data: bytes) -> bytes:
    name_bytes = (name + "\x00").encode("utf-16le")
    hdr = struct.pack(
        VAR_HEADER_FMT,
        VAR_START_ID,
        VAR_ACTIVE,
        0,
        ATTR_NV_BS_RT_TIME_AUTH,
        0,
        b"\x00" * 16,
        0,
        len(name_bytes),
        len(data),
        guid.bytes_le,
    )
    entry = hdr + name_bytes + data
    pad = (-len(entry)) % 4
    return entry + (b"\xff" * pad)


chunks = []
for name, guid, cert_path in [
    ("KEK", EFI_GLOBAL_VARIABLE, kek_path),
    ("PK", EFI_GLOBAL_VARIABLE, pk_path),
    ("db", EFI_IMAGE_SECURITY_DATABASE_GUID, db_path),
]:
    with open(cert_path, "rb") as cf:
        cert_der = cf.read()
    chunks.append(build_auth_var(name, guid, build_esl_x509(cert_der)))

payload = b"".join(chunks)
end_off = VAR_START_OFFSET + len(payload)
if end_off >= len(buf):
    raise SystemExit("ERROR: enrolled Secure Boot payload exceeds OVMF_VARS capacity")
if any(b != 0xFF for b in buf[VAR_START_OFFSET:end_off]):
    raise SystemExit("ERROR: target OVMF_VARS region is not blank (0xFF)")

buf[VAR_START_OFFSET:end_off] = payload
with open(out_path, "wb") as out_fh:
    out_fh.write(buf)
print(f"Enrolled custom PK, KEK, and db into {out_path} ({len(payload)} bytes)")
PY
chmod 644 "${OUT_VARS}"
rm -f "${OUT_DIR}/pk.der" "${OUT_DIR}/kek.der" "${OUT_DIR}/db.der"
echo "PASS: Generated non-snakeoil PK/KEK/db keys and enrolled ${OUT_VARS}."
