#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Deterministic signed immutable EROFS + dm-verity sysext builder (fike/monangar#7).
set -euo pipefail
umask 0022
export TZ=UTC
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
NAME=""
VERSION=""
SRC_DIR=""
OUT_DIR="${REPO_ROOT}/out/sysext"
OS_VERSION="0.2.0"
OS_ARCH="${IBITUS_SYSEXT_ARCH:-x86_64}"
SIGNING_KEY=""
KEY_ID="ibitus-sysext-1"
KERNEL_CERT=""
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
COMPRESSION="${IBITUS_SYSEXT_COMPRESSION:-zstd}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] --name NAME --version VER --src-dir DIR --signing-key PATH \\
           [--key-id ID] [--out-dir DIR] [--os-version VER] [--kernel-cert PATH] \\
           [--source-date-epoch SECS]

Builds a deterministic, zero-shell EROFS + dm-verity sysext image signed with Ed25519
in the canonical format expected by ibitus-os pisasud (ibitus-sysext-v1).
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
        --name)
            require_arg "$@"
            NAME="$2"
            shift 2
            ;;
        --version)
            require_arg "$@"
            VERSION="$2"
            shift 2
            ;;
        --src-dir)
            require_arg "$@"
            SRC_DIR="$2"
            shift 2
            ;;
        --out-dir)
            require_arg "$@"
            OUT_DIR="$2"
            shift 2
            ;;
        --os-version)
            require_arg "$@"
            OS_VERSION="$2"
            shift 2
            ;;
        --signing-key)
            require_arg "$@"
            SIGNING_KEY="$2"
            shift 2
            ;;
        --key-id)
            require_arg "$@"
            KEY_ID="$2"
            shift 2
            ;;
        --kernel-cert)
            require_arg "$@"
            KERNEL_CERT="$2"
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

if ! python3 - "${OUT_DIR}" "${REPO_ROOT}" <<'PY'
import os, sys

raw, repo_root = sys.argv[1], sys.argv[2]
if not raw or not raw.strip():
    raise SystemExit("ERROR: --out-dir must not be empty")
if ".." in raw.replace("\\", "/").split("/"):
    raise SystemExit(f"ERROR: refusing --out-dir containing '..': {raw}")

cleaned = raw.rstrip("/") or "/"
abs_raw = os.path.abspath(cleaned)
probe = "/"
for part in abs_raw.strip("/").split("/"):
    if not part:
        continue
    probe = os.path.join(probe, part)
    if os.path.islink(probe):
        raise SystemExit(f"ERROR: refusing symlink component '{probe}' in --out-dir '{raw}'")

real = os.path.realpath(abs_raw)
real_repo = os.path.realpath(repo_root)
home = os.path.realpath(os.path.expanduser("~"))
in_repo = real_repo not in ("/", home) and real.startswith(real_repo + os.sep)
blocked = {"/", home, real_repo, "/tmp", "/var/tmp", "/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc", "/root", "/sbin", "/sys", "/usr", "/var"}
root_only_blocked = {"/", home, real_repo, "/tmp", "/var/tmp"}
if real in blocked or (not in_repo and any(real.startswith(b + os.sep) for b in blocked if b not in root_only_blocked)):
    raise SystemExit(f"ERROR: refusing unsafe canonical --out-dir '{raw}' (resolved: '{real}')")
PY
then
    exit 2
fi

if ! [[ "${COMPRESSION}" =~ ^(zstd|lz4|lz4hc)$ ]]; then
    echo "ERROR: unsupported IBITUS_SYSEXT_COMPRESSION '${COMPRESSION}' (allowed: zstd, lz4, lz4hc)" >&2
    exit 2
fi

if ! [[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: --source-date-epoch must be an integer, got '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi

if [ -n "${NAME}" ] && ! [[ "${NAME}" =~ ^[a-z0-9_-]{1,64}$ ]]; then
    echo "ERROR: --name must match ^[a-z0-9_-]{1,64}$, got '${NAME}'" >&2
    exit 2
fi

if ! [[ "${KEY_ID}" =~ ^[A-Za-z0-9._:-]{1,64}$ ]]; then
    echo "ERROR: --key-id must match ^[A-Za-z0-9._:-]{1,64}$, got '${KEY_ID}'" >&2
    exit 2
fi

for text_field in "${VERSION}" "${OS_VERSION}" "${OS_ARCH}"; do
    if [[ "${text_field}" == *$'\n'* || "${text_field}" == *$'\r'* ]]; then
        echo "ERROR: version/arch fields must not contain newlines" >&2
        exit 2
    fi
done

if [ "${DRY_RUN}" -eq 1 ]; then
    plan_name="${NAME:-example-sysext}"
    plan_ver="${VERSION:-0.2.0}"
    echo "[dry-run] NAME=${plan_name} VERSION=${plan_ver} OS_VERSION=${OS_VERSION} OS_ARCH=${OS_ARCH} SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH} KEY_ID=${KEY_ID}"
    echo "[dry-run] Would run fail-closed pre-pack audit on <src_dir> (banned shells/interpreters, forbidden_paths, private keys, SUID/SGID, writable modes, broken symlinks, xattrs, executable firmware, .ko CMS signatures)"
    echo "[dry-run] Would execute: mkfs.erofs -z ${COMPRESSION} --all-root -T ${SOURCE_DATE_EPOCH} -U <uuid> ${OUT_DIR}/${plan_name}.erofs <src_dir>"
    echo "[dry-run] Would execute: veritysetup format --data-block-size=4096 --hash-block-size=4096 --hash=sha256 --uuid=<uuid> --salt=<salt> ${OUT_DIR}/${plan_name}.erofs ${OUT_DIR}/${plan_name}.verity && veritysetup verify"
    echo "[dry-run] Would sign canonical ibitus-sysext-v1 message with Ed25519 (${SIGNING_KEY:-<signing-key>}) -> ${OUT_DIR}/${plan_name}.{sig,raw.sig,manifest.json}"
    exit 0
fi

if [ -z "${NAME}" ]; then
    echo "ERROR: --name is required" >&2
    usage >&2
    exit 2
fi
if [ -z "${VERSION}" ]; then
    echo "ERROR: --version is required" >&2
    usage >&2
    exit 2
fi
if ! python3 - "${SRC_DIR}" "${SIGNING_KEY}" "${KERNEL_CERT}" <<'PY'
import os, sys


def reject_symlinks(raw: str, label: str) -> str:
    if ".." in raw.replace("\\", "/").split("/"):
        raise SystemExit(f"ERROR: refusing {label} containing '..': {raw}")
    cleaned = raw.rstrip("/") or "/"
    abs_raw = os.path.abspath(cleaned)
    probe = "/"
    for part in abs_raw.strip("/").split("/"):
        if not part:
            continue
        probe = os.path.join(probe, part)
        if os.path.islink(probe):
            raise SystemExit(f"ERROR: refusing symlink component '{probe}' in {label} '{raw}'")
    return abs_raw


src_dir, signing_key, kernel_cert = sys.argv[1:4]
if not src_dir:
    raise SystemExit("ERROR: --src-dir is required")
abs_src = reject_symlinks(src_dir, "--src-dir")
if not os.path.isdir(abs_src):
    raise SystemExit(f"ERROR: --src-dir must point to an existing non-symlink directory: {src_dir}")

if not signing_key:
    raise SystemExit("ERROR: --signing-key is required")
abs_key = reject_symlinks(signing_key, "--signing-key")
if not os.path.isfile(abs_key) or os.path.getsize(abs_key) == 0:
    raise SystemExit(f"ERROR: --signing-key must point to an existing non-empty regular Ed25519 PEM file: {signing_key}")

if kernel_cert:
    abs_cert = reject_symlinks(kernel_cert, "--kernel-cert")
    if not os.path.isfile(abs_cert) or os.path.getsize(abs_cert) == 0:
        raise SystemExit(f"ERROR: --kernel-cert must point to an existing non-empty regular X.509 file: {kernel_cert}")
PY
then
    exit 1
fi

for req in mkfs.erofs veritysetup openssl python3 awk; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}' (build with toolchain/Dockerfile)" >&2
        exit 1
    fi
done

if ! grep -qi "ED25519" < <(openssl pkey -in "${SIGNING_KEY}" -text -noout 2>/dev/null); then
    echo "ERROR: --signing-key '${SIGNING_KEY}' must be an Ed25519 private key" >&2
    exit 1
fi

MANIFEST_TOML="${REPO_ROOT}/image/rootfs-manifest.toml"
if [ ! -f "${MANIFEST_TOML}" ]; then
    echo "ERROR: missing manifest policy file at ${MANIFEST_TOML}" >&2
    exit 1
fi

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

# Snapshot SRC_DIR into WORK_DIR before auditing so audit and mkfs.erofs operate on identical immutable inputs.
STAGED_ROOT="${WORK_DIR}/staged-root"
cp -a --no-dereference "${SRC_DIR}" "${STAGED_ROOT}"

# Fail-closed pre-pack audit on STAGED_ROOT using Python 3.14 stdlib + openssl cms (zero python3-cryptography).
python3 - "${STAGED_ROOT}" "${MANIFEST_TOML}" "${KERNEL_CERT}" "${WORK_DIR}" <<'PY'
import gzip
import lzma
import os
import re
import stat
import struct
import subprocess
import sys
import tomllib

src_dir = os.path.realpath(sys.argv[1])
manifest_path = sys.argv[2]
kernel_cert = sys.argv[3]
work_dir = sys.argv[4]

MAX_KMOD_DECOMPRESSED_BYTES = 64 * 1024 * 1024

with open(manifest_path, "rb") as fh:
    manifest = tomllib.load(fh)
forbidden = [p.lstrip("/") for p in manifest.get("policy", {}).get("forbidden_paths", [])]
if not forbidden:
    raise SystemExit(f"ERROR: empty policy.forbidden_paths in {manifest_path}")

banned_basenames = {
    "sh", "bash", "ash", "dash", "zsh", "ksh", "csh", "tcsh", "fish",
    "busybox", "toybox", "env", "sshd", "ssh", "dropbear", "sudo", "su", "doas",
    "pkexec", "nsenter", "chroot", "python", "python3", "perl", "ruby", "node",
    "lua", "awk", "gawk", "mawk", "gcc", "cc", "clang", "curl", "wget", "nc",
    "ncat", "socat",
}
banned_versioned_re = re.compile(
    r"^(python|perl|ruby|node|lua|gawk|awk|gcc|clang|php|tclsh|wish)[0-9][0-9._-]*$"
)
private_key_re = re.compile(rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----")
private_key_exts = (".key", ".p12", ".pfx", ".agekey")
kmod_magic = b"~Module signature appended~\n"
known_kmod_exts = (".ko", ".ko.zst", ".ko.xz", ".ko.gz")
unsupported_kmod_re = re.compile(r"\.ko\.[A-Za-z0-9_+-]+$")

kernel_cert_pem = ""
if kernel_cert:
    kernel_cert_pem = os.path.join(work_dir, "kernel-cert.pem")
    with open(kernel_cert, "rb") as fh:
        cert_head = fh.read(65537)
    if len(cert_head) > 65536:
        raise SystemExit(f"ERROR: --kernel-cert '{kernel_cert}' exceeds 64 KiB limit")
    if b"-----BEGIN CERTIFICATE-----" in cert_head:
        res = subprocess.run(
            ["openssl", "x509", "-inform", "PEM", "-in", kernel_cert, "-out", kernel_cert_pem],
            capture_output=True,
            text=True,
            check=False,
        )
    else:
        res = subprocess.run(
            ["openssl", "x509", "-inform", "DER", "-in", kernel_cert, "-out", kernel_cert_pem],
            capture_output=True,
            text=True,
            check=False,
        )
    if res.returncode != 0:
        raise SystemExit(f"ERROR: invalid --kernel-cert '{kernel_cert}': {res.stderr.strip()}")

for rel in forbidden:
    candidate = os.path.join(src_dir, rel)
    if os.path.lexists(candidate):
        raise SystemExit(f"ERROR: forbidden binary, symlink, or file '{rel}' found in staged sysext")


def resolve_in_root(link_path: str) -> str:
    cur = link_path
    for _ in range(16):
        if not os.path.islink(cur):
            if not os.path.lexists(cur):
                return ""
            return cur
        target = os.readlink(cur)
        if not target:
            return ""
        if target.startswith("/"):
            nxt = os.path.normpath(os.path.join(src_dir, target.lstrip("/")))
        else:
            nxt = os.path.normpath(os.path.join(os.path.dirname(cur), target))
        if nxt != src_dir and not nxt.startswith(src_dir + os.sep):
            return ""
        cur = nxt
    return ""


def check_no_private_key(path: str) -> None:
    overlap = b""
    chunk_size = 1024 * 1024
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(chunk_size)
            if not chunk:
                break
            buf = overlap + chunk
            if private_key_re.search(buf):
                raise SystemExit(f"ERROR: PEM PRIVATE KEY material detected in immutable sysext: {path}")
            overlap = buf[-64:]


def parse_der_tlv(buf: bytes, off: int, rel: str, label: str) -> tuple[int, int, int]:
    if off >= len(buf) or off + 2 > len(buf):
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} truncated DER header")
    tag = buf[off]
    l0 = buf[off + 1]
    if l0 == 0x80:
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} uses forbidden indefinite DER length")
    if l0 < 0x80:
        val_off = off + 2
        length = l0
    else:
        num_octets = l0 & 0x7F
        if num_octets == 0 or num_octets > 4 or off + 2 + num_octets > len(buf):
            raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} has invalid DER length bytes")
        len_bytes = buf[off + 2 : off + 2 + num_octets]
        if len_bytes[0] == 0:
            raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} has non-minimal DER length")
        length = int.from_bytes(len_bytes, "big")
        if length < 0x80:
            raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} has non-canonical long-form DER length")
        val_off = off + 2 + num_octets
    end = val_off + length
    if end > len(buf):
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS {label} truncated DER body")
    return tag, val_off, end


def validate_der_cms_signed_data(cms_der: bytes, rel: str) -> None:
    tag, val_off, end = parse_der_tlv(cms_der, 0, rel, "ContentInfo")
    if tag != 0x30:
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS payload is not DER SEQUENCE")
    if end != len(cms_der):
        raise SystemExit(
            f"ERROR: kernel module '{rel}' detached CMS DER length ({end}) != sig_len ({len(cms_der)})"
        )
    oid_tag, oid_val_off, oid_end = parse_der_tlv(cms_der, val_off, rel, "contentType OID")
    signed_data_oid = bytes.fromhex("2a864886f70d010702")
    if oid_tag != 0x06 or cms_der[oid_val_off:oid_end] != signed_data_oid:
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS contentType is not PKCS#7 signedData")
    ctx_tag, _ctx_val_off, ctx_end = parse_der_tlv(cms_der, oid_end, rel, "SignedData [0]")
    if ctx_tag != 0xA0 or ctx_end != end:
        raise SystemExit(f"ERROR: kernel module '{rel}' detached CMS SignedData envelope malformed or has trailing data")


def read_bounded_stream(fh, rel: str, limit: int) -> bytes:
    chunks = []
    total = 0
    while True:
        chunk = fh.read(65536)
        if not chunk:
            break
        total += len(chunk)
        if total > limit:
            raise SystemExit(
                f"ERROR: decompressed kernel module '{rel}' exceeds {limit} byte limit"
            )
        chunks.append(chunk)
    return b"".join(chunks)


def is_elf_relocatable(path: str) -> bool:
    try:
        with open(path, "rb") as fh:
            hdr = fh.read(20)
    except OSError:
        return False
    if len(hdr) < 18 or hdr[:4] != b"\x7fELF":
        return False
    ei_data = hdr[5]
    if ei_data == 1:
        e_type = int.from_bytes(hdr[16:18], "little")
    elif ei_data == 2:
        e_type = int.from_bytes(hdr[16:18], "big")
    else:
        return False
    return e_type == 1


def verify_kernel_module(path: str, rel: str, idx: int) -> None:
    lower_rel = rel.lower()
    try:
        if lower_rel.endswith(".ko.zst"):
            try:
                from compression import zstd
            except ImportError as exc:
                raise SystemExit(
                    f"ERROR: Python 3.14 compression.zstd module required to inspect '{rel}': {exc}"
                )
            with zstd.open(path, "rb") as zfh:
                data = read_bounded_stream(zfh, rel, MAX_KMOD_DECOMPRESSED_BYTES)
        elif lower_rel.endswith(".ko.xz"):
            with lzma.open(path, "rb") as xfh:
                data = read_bounded_stream(xfh, rel, MAX_KMOD_DECOMPRESSED_BYTES)
        elif lower_rel.endswith(".ko.gz"):
            with gzip.open(path, "rb") as gfh:
                data = read_bounded_stream(gfh, rel, MAX_KMOD_DECOMPRESSED_BYTES)
        elif lower_rel.endswith(".ko"):
            with open(path, "rb") as fh:
                data = read_bounded_stream(fh, rel, MAX_KMOD_DECOMPRESSED_BYTES)
        else:
            raise SystemExit(f"ERROR: unsupported kernel module compression for '{rel}'")
    except SystemExit:
        raise
    except Exception as exc:
        raise SystemExit(f"ERROR: failed decompressing kernel module '{rel}': {exc}") from exc

    if len(data) < 40 or not data.endswith(kmod_magic):
        raise SystemExit(f"ERROR: unsigned or truncated kernel module '{rel}' (missing module signature magic)")

    # struct module_signature: algo(B), hash(B), id_type(B), signer_len(B), key_id_len(B), pad(3s), sig_len(I)
    trailer = data[-40:-28]
    _algo, _hash_id, id_type, _signer_len, _key_id_len, _pad, sig_len = struct.unpack(">BBBBB3sI", trailer)
    if id_type != 2:
        raise SystemExit(f"ERROR: kernel module '{rel}' has unsupported module_signature id_type={id_type} (expected 2=PKCS#7/CMS)")
    if sig_len == 0 or 40 + sig_len > len(data):
        raise SystemExit(f"ERROR: kernel module '{rel}' has invalid sig_len={sig_len}")

    payload_len = len(data) - 40 - sig_len
    module_payload = data[:payload_len]
    cms_der = data[payload_len : payload_len + sig_len]
    validate_der_cms_signed_data(cms_der, rel)

    if not kernel_cert_pem:
        raise SystemExit(
            f"ERROR: --kernel-cert is required to verify signed kernel module '{rel}'"
        )

    sig_path = os.path.join(work_dir, f"kmod-{idx}.p7s")
    mod_path = os.path.join(work_dir, f"kmod-{idx}.payload")
    with open(sig_path, "wb") as sf:
        sf.write(cms_der)
    with open(mod_path, "wb") as mf:
        mf.write(module_payload)
    res = subprocess.run(
        [
            "openssl", "cms", "-verify",
            "-inform", "DER",
            "-in", sig_path,
            "-content", mod_path,
            "-binary",
            "-CAfile", kernel_cert_pem,
            "-certfile", kernel_cert_pem,
            "-purpose", "any",
            "-partial_chain",
            "-out", os.devnull,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    os.unlink(sig_path)
    os.unlink(mod_path)
    if res.returncode != 0:
        raise SystemExit(
            f"ERROR: kernel module '{rel}' CMS signature verification failed against --kernel-cert: {res.stderr.strip()}"
        )


kmod_counter = 0


def audit_entry(path: str) -> None:
    global kmod_counter
    st = os.lstat(path)
    base = os.path.basename(path)
    rel = "." if path == src_dir else os.path.relpath(path, src_dir).replace("\\", "/")

    base_lower = base.lower()
    if path != src_dir and (base_lower in banned_basenames or banned_versioned_re.match(base_lower)):
        raise SystemExit(f"ERROR: banned shell/interpreter basename '{base}' detected in staged sysext: {path}")
    if path != src_dir and base_lower.endswith(private_key_exts):
        raise SystemExit(f"ERROR: forbidden private key file '{base}' detected in immutable sysext: {path}")
    if st.st_mode & (stat.S_ISUID | stat.S_ISGID):
        raise SystemExit(f"ERROR: SUID/SGID bit detected in staged sysext {src_dir}: {path}")
    if not stat.S_ISLNK(st.st_mode) and (st.st_mode & 0o022):
        raise SystemExit(
            f"ERROR: group/world-writable mode {oct(stat.S_IMODE(st.st_mode))} detected in staged sysext: {path}"
        )

    if not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)):
        raise SystemExit(f"ERROR: unsupported special file type detected in staged sysext: {path}")

    if not hasattr(os, "listxattr"):
        raise SystemExit("ERROR: os.listxattr is required for fail-closed xattr auditing")
    xattrs = os.listxattr(path, follow_symlinks=False)
    if "security.capability" in xattrs:
        raise SystemExit(f"ERROR: forbidden 'security.capability' xattr detected in staged sysext: {path}")
    for xa in xattrs:
        if xa.startswith(("user.", "security.")):
            os.removexattr(path, xa, follow_symlinks=False)

    if stat.S_ISLNK(st.st_mode):
        resolved = resolve_in_root(path)
        if not resolved or not os.path.lexists(resolved):
            raise SystemExit(f"ERROR: broken or escaping symlink in staged sysext: {path} -> {os.readlink(path)}")
        return

    if stat.S_ISREG(st.st_mode):
        check_no_private_key(path)
        if rel.startswith(("usr/lib/firmware/", "lib/firmware/")):
            if st.st_mode & 0o111:
                raise SystemExit(
                    f"ERROR: executable firmware blob {oct(stat.S_IMODE(st.st_mode))} forbidden in sysext: {rel}"
                )
        lower_rel = rel.lower()
        if lower_rel.endswith(known_kmod_exts) or unsupported_kmod_re.search(lower_rel):
            kmod_counter += 1
            verify_kernel_module(path, rel, kmod_counter)
        elif lower_rel.startswith(("usr/lib/modules/", "lib/modules/")) and is_elf_relocatable(path):
            raise SystemExit(
                f"ERROR: disguised ELF ET_REL kernel module detected without .ko suffix: '{rel}'"
            )


audit_entry(src_dir)
for dirpath, dirnames, filenames in os.walk(src_dir, followlinks=False):
    for name in sorted(dirnames) + sorted(filenames):
        audit_entry(os.path.join(dirpath, name))
PY

# Derive deterministic UUIDv4-formatted UUID and 64-hex dm-verity salt if not explicitly overridden.
read -r SYSEXT_UUID VERITY_SALT < <(
    python3 - "${NAME}" "${VERSION}" "${IBITUS_SYSEXT_UUID:-}" "${IBITUS_VERITY_SALT:-}" <<'PY'
import hashlib, re, sys

name, version, raw_uuid, raw_salt = sys.argv[1:5]
if raw_uuid:
    if not re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", raw_uuid):
        raise SystemExit(f"ERROR: invalid IBITUS_SYSEXT_UUID '{raw_uuid}'")
    erofs_uuid = raw_uuid.lower()
else:
    h = bytearray(hashlib.sha256(b"ibitus-sysext-uuid\0" + name.encode("utf-8") + b"\0" + version.encode("utf-8")).digest()[:16])
    h[6] = (h[6] & 0x0F) | 0x40
    h[8] = (h[8] & 0x3F) | 0x80
    hx = h.hex()
    erofs_uuid = f"{hx[0:8]}-{hx[8:12]}-{hx[12:16]}-{hx[16:20]}-{hx[20:32]}"

if raw_salt:
    if not re.fullmatch(r"[0-9a-fA-F]{64}", raw_salt):
        raise SystemExit(f"ERROR: invalid IBITUS_VERITY_SALT '{raw_salt}' (expected 64 hex chars)")
    verity_salt = raw_salt.lower()
else:
    verity_salt = hashlib.sha256(b"ibitus-sysext-salt\0" + name.encode("utf-8") + b"\0" + version.encode("utf-8")).hexdigest()

print(erofs_uuid, verity_salt)
PY
)

export TZ=UTC
export LC_ALL=C
export SOURCE_DATE_EPOCH

EROFS_IMG="${OUT_DIR}/${NAME}.erofs"
VERITY_IMG="${OUT_DIR}/${NAME}.verity"
HASH_FILE="${OUT_DIR}/${NAME}.roothash"
VERITY_ENV="${OUT_DIR}/${NAME}.verity.env"
SIG_JSON="${OUT_DIR}/${NAME}.sig"
RAW_SIG="${OUT_DIR}/${NAME}.raw.sig"
MANIFEST_JSON="${OUT_DIR}/${NAME}.manifest.json"

STAGE_EROFS="${WORK_DIR}/${NAME}.erofs"
STAGE_VERITY="${WORK_DIR}/${NAME}.verity"
STAGE_HASH_FILE="${WORK_DIR}/${NAME}.roothash"
STAGE_VERITY_ENV="${WORK_DIR}/${NAME}.verity.env"

mkfs.erofs -z "${COMPRESSION}" --all-root -T "${SOURCE_DATE_EPOCH}" -U "${SYSEXT_UUID}" "${STAGE_EROFS}" "${STAGED_ROOT}"

verity_out="$(
    veritysetup format \
        --data-block-size=4096 \
        --hash-block-size=4096 \
        --hash=sha256 \
        --uuid="${SYSEXT_UUID}" \
        --salt="${VERITY_SALT}" \
        "${STAGE_EROFS}" "${STAGE_VERITY}"
)"
printf '%s\n' "${verity_out}"

data_blocks="$(printf '%s\n' "${verity_out}" | awk '/^Data blocks:/ {print $3}')"
root_hash="$(printf '%s\n' "${verity_out}" | awk '/^Root hash:/ {print tolower($3)}')"
if ! [[ "${data_blocks}" =~ ^[0-9]+$ ]] || ! [[ "${root_hash}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: failed to parse veritysetup metadata (data_blocks='${data_blocks}', root_hash='${root_hash}')" >&2
    exit 1
fi
num_sectors=$((data_blocks * 8))

veritysetup verify "${STAGE_EROFS}" "${STAGE_VERITY}" "${root_hash}"

CANON_MSG="${WORK_DIR}/sysext.canon"
STAGE_RAW_SIG="${WORK_DIR}/sysext.raw.sig"
PUB_PEM="${WORK_DIR}/sysext.pub.pem"
STAGE_SIG_JSON="${WORK_DIR}/sysext.sig"
STAGE_MANIFEST_JSON="${WORK_DIR}/sysext.manifest.json"

# Build canonical message compatible with ibitus-os/crates/pisasud/src/sysext.rs:
# b"ibitus-sysext-v1\0" || <name> || b"\0" || <verity_root_hash_lower_hex_64> || b"\0" || <raw_32B_sha256_of_erofs>
IMAGE_SHA256="$(
    python3 - "${STAGE_EROFS}" "${NAME}" "${root_hash}" "${CANON_MSG}" <<'PY'
import hashlib, os, sys

MAX_SYSEXT_IMAGE_BYTES = 256 * 1024 * 1024

erofs_path, name, root_hash, canon_out = sys.argv[1:5]
size = os.path.getsize(erofs_path)
if size < 1028 or size > MAX_SYSEXT_IMAGE_BYTES:
    raise SystemExit(f"ERROR: generated EROFS image size {size} outside bounds [1028, {MAX_SYSEXT_IMAGE_BYTES}]")
h = hashlib.sha256()
magic = b""
with open(erofs_path, "rb") as fh:
    head = fh.read(1028)
    magic = head[1024:1028]
    h.update(head)
    while True:
        chunk = fh.read(65536)
        if not chunk:
            break
        h.update(chunk)
if magic != b"\xe2\xe1\xf5\xe0":
    raise SystemExit("ERROR: generated EROFS image missing valid superblock magic")
digest = h.digest()
msg = b"ibitus-sysext-v1\x00" + name.encode("utf-8") + b"\x00" + root_hash.lower().encode("ascii") + b"\x00" + digest
with open(canon_out, "wb") as fh:
    fh.write(msg)
print(digest.hex())
PY
)"

openssl pkeyutl -sign -rawin -inkey "${SIGNING_KEY}" -in "${CANON_MSG}" -out "${STAGE_RAW_SIG}"
openssl pkey -in "${SIGNING_KEY}" -pubout -out "${PUB_PEM}"
openssl pkeyutl -verify -rawin -pubin -inkey "${PUB_PEM}" -in "${CANON_MSG}" -sigfile "${STAGE_RAW_SIG}" >/dev/null

python3 - \
    "${STAGE_RAW_SIG}" \
    "${KEY_ID}" \
    "${NAME}" \
    "${VERSION}" \
    "${OS_VERSION}" \
    "${OS_ARCH}" \
    "${SYSEXT_UUID}" \
    "${VERITY_SALT}" \
    "${data_blocks}" \
    "${num_sectors}" \
    "${IMAGE_SHA256}" \
    "${root_hash}" \
    "${SOURCE_DATE_EPOCH}" \
    "${COMPRESSION}" \
    "${STAGE_SIG_JSON}" \
    "${STAGE_MANIFEST_JSON}" <<'PY'
import base64, json, sys

(
    raw_sig_path,
    key_id,
    name,
    version,
    os_version,
    os_arch,
    erofs_uuid,
    verity_salt,
    data_blocks_s,
    num_sectors_s,
    image_sha256,
    root_hash,
    epoch_s,
    compression,
    sig_out,
    manifest_out,
) = sys.argv[1:17]

with open(raw_sig_path, "rb") as fh:
    raw_sig = fh.read()
if len(raw_sig) != 64:
    raise SystemExit(f"ERROR: expected 64-byte Ed25519 signature, got {len(raw_sig)}")
sig_b64 = base64.b64encode(raw_sig).decode("ascii")

sig_doc = {
    "key_id": key_id,
    "signature_b64": sig_b64,
}
with open(sig_out, "w", encoding="utf-8") as fh:
    json.dump(sig_doc, fh, indent=2)
    fh.write("\n")

manifest_doc = {
    "schema_version": 1,
    "name": name,
    "version": version,
    "os_version": os_version,
    "os_arch": os_arch,
    "erofs_uuid": erofs_uuid,
    "verity_salt": verity_salt,
    "data_blocks": int(data_blocks_s),
    "num_sectors": int(num_sectors_s),
    "image_sha256": image_sha256,
    "verity_root_hash": root_hash,
    "key_id": key_id,
    "signature_b64": sig_b64,
    "source_date_epoch": int(epoch_s),
    "compression": compression,
}
with open(manifest_out, "w", encoding="utf-8") as fh:
    json.dump(manifest_doc, fh, indent=2)
    fh.write("\n")
PY

printf '%s\n' "${root_hash}" > "${STAGE_HASH_FILE}"
cat > "${STAGE_VERITY_ENV}" <<EOF
DATA_BLOCKS=${data_blocks}
NUM_SECTORS=${num_sectors}
ROOT_HASH=${root_hash}
SALT=${VERITY_SALT}
HASH_START_BLOCK=1
EOF

mkdir -p "${OUT_DIR}"
install -m 0644 "${STAGE_EROFS}" "${EROFS_IMG}"
install -m 0644 "${STAGE_VERITY}" "${VERITY_IMG}"
install -m 0644 "${STAGE_RAW_SIG}" "${RAW_SIG}"
install -m 0644 "${STAGE_SIG_JSON}" "${SIG_JSON}"
install -m 0644 "${STAGE_MANIFEST_JSON}" "${MANIFEST_JSON}"
install -m 0644 "${STAGE_HASH_FILE}" "${HASH_FILE}"
install -m 0644 "${STAGE_VERITY_ENV}" "${VERITY_ENV}"

echo "Built signed immutable sysext '${NAME}' (${VERSION}):"
echo "  erofs:    ${EROFS_IMG} (sha256=${IMAGE_SHA256})"
echo "  verity:   ${VERITY_IMG} (roothash=${root_hash})"
echo "  sig:      ${SIG_JSON} (key_id=${KEY_ID})"
echo "  manifest: ${MANIFEST_JSON}"
