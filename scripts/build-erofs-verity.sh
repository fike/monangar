#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Deterministic EROFS + dm-verity rootfs image builder (PoC-1).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
ROOTFS_UUID="${IBITUS_EROFS_UUID:-11111111-2222-4333-8444-555555555555}"
VERITY_SALT="${IBITUS_VERITY_SALT:-1111111122222222333333334444444455555555666666667777777788888888}"
COMPRESSION="${IBITUS_EROFS_COMPRESSION:-zstd}"
DRY_RUN=0
AUDIT_ONLY=0
ALLOW_MINIMAL_ROOTFS=0
ROOTFS_DIR=""
OUT_DIR="${REPO_ROOT}/out"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--audit-only] [--allow-minimal-rootfs] [--rootfs-dir DIR] [--out-dir DIR]

Builds a deterministic EROFS rootfs image and dm-verity hash tree.
  --audit-only            Run the strict pre-pack rootfs audit only (no mkfs.erofs/veritysetup).
  --allow-minimal-rootfs  Permit minimal PoC/substrate rootfs missing sibling system_cotes.daemons.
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
        --audit-only)
            AUDIT_ONLY=1
            shift
            ;;
        --allow-minimal-rootfs)
            ALLOW_MINIMAL_ROOTFS=1
            shift
            ;;
        --rootfs-dir)
            require_arg "$@"
            ROOTFS_DIR="$2"
            shift 2
            ;;
        --out-dir)
            require_arg "$@"
            OUT_DIR="$2"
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

if ! [[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: SOURCE_DATE_EPOCH must be an integer, got '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi

EROFS_IMG="${OUT_DIR}/ibitus-rootfs.erofs"
VERITY_IMG="${OUT_DIR}/ibitus-rootfs.verity"
HASH_FILE="${OUT_DIR}/ibitus-rootfs.roothash"
VERITY_ENV="${OUT_DIR}/ibitus-rootfs.verity.env"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH}"
    echo "[dry-run] Would validate system_cotes binary parity, zero SUID/SGID, zero forbidden paths, zero broken symlinks, and zero file capabilities in rootfs"
    echo "[dry-run] Would execute: mkfs.erofs -z ${COMPRESSION} --all-root -T ${SOURCE_DATE_EPOCH} -U ${ROOTFS_UUID} ${EROFS_IMG} <rootfs_dir>"
    echo "[dry-run] Would execute: veritysetup format --data-block-size=4096 --hash-block-size=4096 --hash=sha256 --uuid=${ROOTFS_UUID} --salt=${VERITY_SALT} ${EROFS_IMG} ${VERITY_IMG} -> ${HASH_FILE}, ${VERITY_ENV}"
    echo "[dry-run] Would verify integrity with: veritysetup verify ${EROFS_IMG} ${VERITY_IMG} <root_hash>"
    exit 0
fi

if [ -z "${ROOTFS_DIR}" ]; then
    echo "ERROR: --rootfs-dir must point to an existing staged rootfs directory" >&2
    exit 1
fi
if ! ROOTFS_ABS="$(ibitus_reject_symlink_path "--rootfs-dir" "${ROOTFS_DIR}")"; then
    exit 1
fi
if [ ! -d "${ROOTFS_ABS}" ]; then
    echo "ERROR: --rootfs-dir must point to an existing non-symlink directory: ${ROOTFS_DIR}" >&2
    exit 1
fi

if [ "${AUDIT_ONLY}" -eq 1 ]; then
    required_tools=(python3)
else
    required_tools=(mkfs.erofs veritysetup python3 awk)
fi
for req in "${required_tools[@]}"; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}' (build with toolchain/Dockerfile)" >&2
        exit 1
    fi
done

WORK_DIR=""
STAGED_ROOT="${ROOTFS_ABS}"
STRIP_XATTRS=0
if [ "${AUDIT_ONLY}" -eq 0 ]; then
    WORK_DIR="$(mktemp -d)"
    # shellcheck disable=SC2329
    cleanup() {
        rm -rf "${WORK_DIR}"
    }
    trap cleanup EXIT
    # Snapshot ROOTFS_DIR before auditing so audit and mkfs.erofs operate on identical inputs (no TOCTOU).
    STAGED_ROOT="${WORK_DIR}/staged-root"
    cp -a --no-dereference "${ROOTFS_ABS}" "${STAGED_ROOT}"
    STRIP_XATTRS=1
fi

# Enforce manifest forbidden paths, system_cotes binary parity (0755/0555 regular files,
# no ntp-ctl supervised as a daemon), banned shell/interpreter basenames (incl. versioned),
# zero private keys (streaming scan, no size bypass), zero special files, zero group/world-writable
# modes (umask determinism), zero SUID/SGID, zero broken/escaping symlinks, and fail-closed
# xattr auditing/stripping matching scripts/build-sysext.sh.
python3 - "${STAGED_ROOT}" "${REPO_ROOT}/image/rootfs-manifest.toml" "${ALLOW_MINIMAL_ROOTFS}" "${STRIP_XATTRS}" <<'PY'
import os
import re
import stat
import sys
import tomllib

rootfs = os.path.realpath(sys.argv[1])
manifest_path = sys.argv[2]
allow_minimal = sys.argv[3] == "1"
strip_xattrs = sys.argv[4] == "1"

with open(manifest_path, "rb") as fh:
    manifest = tomllib.load(fh)
forbidden = [p.lstrip("/") for p in manifest.get("policy", {}).get("forbidden_paths", [])]
if not forbidden:
    print(f"ERROR: empty policy.forbidden_paths in {manifest_path}", file=sys.stderr)
    raise SystemExit(1)

def check_staged_binary(abs_guest_path: str, label: str) -> None:
    if not isinstance(abs_guest_path, str) or not abs_guest_path.startswith("/"):
        print(f"ERROR: {label} must be an absolute path, got {abs_guest_path!r}", file=sys.stderr)
        raise SystemExit(1)
    candidate = os.path.normpath(os.path.join(rootfs, abs_guest_path.lstrip("/")))
    if candidate != rootfs and not candidate.startswith(rootfs + os.sep):
        print(f"ERROR: {label} escapes rootfs: {abs_guest_path}", file=sys.stderr)
        raise SystemExit(1)
    if not os.path.lexists(candidate):
        print(f"ERROR: required {label} binary missing from staged rootfs: {abs_guest_path}", file=sys.stderr)
        raise SystemExit(1)
    st = os.lstat(candidate)
    if not stat.S_ISREG(st.st_mode):
        print(f"ERROR: required {label} must be a regular non-symlink file: {abs_guest_path}", file=sys.stderr)
        raise SystemExit(1)
    mode = stat.S_IMODE(st.st_mode)
    if mode not in (0o755, 0o555):
        print(
            f"ERROR: required {label} '{abs_guest_path}' must have mode 0755 or 0555, got {oct(mode)}",
            file=sys.stderr,
        )
        raise SystemExit(1)

sys_cotes = manifest.get("system_cotes", {})
pid1_path = sys_cotes.get("pid1")
if not pid1_path:
    print(f"ERROR: missing system_cotes.pid1 in {manifest_path}", file=sys.stderr)
    raise SystemExit(1)
check_staged_binary(pid1_path, "system_cotes.pid1")

if not allow_minimal:
    daemons = sys_cotes.get("daemons", [])
    if not daemons:
        print(f"ERROR: empty system_cotes.daemons in {manifest_path}", file=sys.stderr)
        raise SystemExit(1)
    for dpath in daemons:
        check_staged_binary(dpath, "system_cotes.daemons")
    storage_bins = manifest.get("storage_utils", {}).get("binaries", [])
    if not storage_bins:
        print(f"ERROR: empty storage_utils.binaries in {manifest_path}", file=sys.stderr)
        raise SystemExit(1)
    for spath in storage_bins:
        check_staged_binary(spath, "storage_utils.binaries")

cotes_toml_path = os.path.join(rootfs, "usr/lib/ibitus/system-cotes.toml")
if os.path.lexists(cotes_toml_path):
    if os.path.islink(cotes_toml_path):
        print("ERROR: /usr/lib/ibitus/system-cotes.toml must not be a symlink", file=sys.stderr)
        raise SystemExit(1)
    with open(cotes_toml_path, "rb") as cfh:
        cotes_cfg = tomllib.load(cfh)
    for entry in cotes_cfg.get("cotes", []):
        exec_path = entry.get("exec_path", "")
        cname = entry.get("name", "<unnamed>")
        if exec_path == "/usr/libexec/ibitus/ntp-ctl":
            print(
                f"ERROR: one-shot CLI '{exec_path}' must not be supervised as a [[cotes]] daemon ('{cname}')",
                file=sys.stderr,
            )
            raise SystemExit(1)
        check_staged_binary(exec_path, f"system-cotes.toml[{cname}]")

banned_basenames = {
    "sh", "bash", "ash", "dash", "zsh", "ksh", "csh", "tcsh", "fish",
    "busybox", "toybox", "env", "sshd", "ssh", "dropbear", "sudo", "su", "doas",
    "pkexec", "nsenter", "chroot", "python", "python3", "perl", "ruby", "node",
    "lua", "awk", "gawk", "mawk", "gcc", "cc", "clang", "curl", "wget", "nc",
    "ncat", "socat",
}
banned_versioned_re = re.compile(
    r"^(sh|bash|ash|dash|zsh|ksh|csh|tcsh|fish|python|perl|ruby|node|lua|gawk|awk|gcc|clang|php|tclsh|wish)[0-9][0-9._-]*$"
)
private_key_re = re.compile(rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----")
private_key_exts = (".key", ".p12", ".pfx", ".agekey")

for rel in forbidden:
    candidate = os.path.join(rootfs, rel)
    if os.path.lexists(candidate):
        print(f"ERROR: forbidden binary, symlink, or file '{rel}' found in staged rootfs", file=sys.stderr)
        raise SystemExit(1)


def resolve_in_rootfs(link_path: str) -> str:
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
            nxt = os.path.normpath(os.path.join(rootfs, target.lstrip("/")))
        else:
            nxt = os.path.normpath(os.path.join(os.path.dirname(cur), target))
        if nxt != rootfs and not nxt.startswith(rootfs + os.sep):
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
                print(f"ERROR: PEM PRIVATE KEY material detected in immutable rootfs: {path}", file=sys.stderr)
                raise SystemExit(1)
            overlap = buf[-64:]


def audit_entry(path: str) -> None:
    st = os.lstat(path)
    base = os.path.basename(path)
    base_lower = base.lower()
    if path != rootfs and (base_lower in banned_basenames or banned_versioned_re.match(base_lower)):
        print(f"ERROR: banned shell/interpreter basename '{base}' detected in staged rootfs: {path}", file=sys.stderr)
        raise SystemExit(1)
    if path != rootfs and base_lower.endswith(private_key_exts):
        print(f"ERROR: forbidden private key file '{base}' detected in immutable rootfs: {path}", file=sys.stderr)
        raise SystemExit(1)
    if st.st_mode & (stat.S_ISUID | stat.S_ISGID):
        print(f"ERROR: SUID/SGID bit detected in staged rootfs {rootfs}: {path}", file=sys.stderr)
        raise SystemExit(1)
    if not stat.S_ISLNK(st.st_mode) and (st.st_mode & 0o022):
        print(
            f"ERROR: group/world-writable mode {oct(stat.S_IMODE(st.st_mode))} detected in staged rootfs: {path}",
            file=sys.stderr,
        )
        raise SystemExit(1)
    if not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)):
        print(f"ERROR: unsupported special file type detected in staged rootfs: {path}", file=sys.stderr)
        raise SystemExit(1)
    if not hasattr(os, "listxattr"):
        print("ERROR: os.listxattr is required for fail-closed xattr auditing", file=sys.stderr)
        raise SystemExit(1)
    xattrs = os.listxattr(path, follow_symlinks=False)
    if "security.capability" in xattrs:
        print(f"ERROR: forbidden 'security.capability' xattr detected in staged rootfs: {path}", file=sys.stderr)
        raise SystemExit(1)
    if strip_xattrs:
        for xa in xattrs:
            if xa.startswith(("user.", "security.")):
                os.removexattr(path, xa, follow_symlinks=False)
    if stat.S_ISREG(st.st_mode):
        check_no_private_key(path)
    if stat.S_ISLNK(st.st_mode):
        resolved = resolve_in_rootfs(path)
        if not resolved or not os.path.lexists(resolved):
            print(f"ERROR: broken or escaping symlink in staged rootfs: {path} -> {os.readlink(path)}", file=sys.stderr)
            raise SystemExit(1)


audit_entry(rootfs)
for dirpath, dirnames, filenames in os.walk(rootfs, followlinks=False):
    for name in sorted(dirnames) + sorted(filenames):
        audit_entry(os.path.join(dirpath, name))
PY

if [ "${AUDIT_ONLY}" -eq 1 ]; then
    echo "PASS: rootfs pre-pack audit succeeded (${ROOTFS_DIR})"
    exit 0
fi

export TZ=UTC
export LC_ALL=C
export SOURCE_DATE_EPOCH

mkdir -p "${OUT_DIR}"
rm -f "${EROFS_IMG}" "${VERITY_IMG}" "${HASH_FILE}" "${VERITY_ENV}"
mkfs.erofs -z "${COMPRESSION}" --all-root -T "${SOURCE_DATE_EPOCH}" -U "${ROOTFS_UUID}" "${EROFS_IMG}" "${STAGED_ROOT}"

verity_out="$(
    veritysetup format \
        --data-block-size=4096 \
        --hash-block-size=4096 \
        --hash=sha256 \
        --uuid="${ROOTFS_UUID}" \
        --salt="${VERITY_SALT}" \
        "${EROFS_IMG}" "${VERITY_IMG}"
)"
printf '%s\n' "${verity_out}"

data_blocks="$(printf '%s\n' "${verity_out}" | awk '/^Data blocks:/ {print $3}')"
root_hash="$(printf '%s\n' "${verity_out}" | awk '/^Root hash:/ {print $3}')"
if [ -z "${data_blocks}" ] || [ -z "${root_hash}" ]; then
    echo "ERROR: failed to parse veritysetup metadata" >&2
    exit 1
fi
num_sectors=$((data_blocks * 8))

printf '%s\n' "${root_hash}" > "${HASH_FILE}"
cat > "${VERITY_ENV}" <<EOF
DATA_BLOCKS=${data_blocks}
NUM_SECTORS=${num_sectors}
ROOT_HASH=${root_hash}
SALT=${VERITY_SALT}
HASH_START_BLOCK=1
EOF

veritysetup verify "${EROFS_IMG}" "${VERITY_IMG}" "${root_hash}"
echo "Built deterministic EROFS + dm-verity root hash: ${root_hash} (data_blocks=${data_blocks}, sectors=${num_sectors})"
