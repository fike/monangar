#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Deterministic EROFS + dm-verity rootfs image builder (PoC-1).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
ROOTFS_UUID="${IBITUS_EROFS_UUID:-11111111-2222-4333-8444-555555555555}"
VERITY_SALT="${IBITUS_VERITY_SALT:-1111111122222222333333334444444455555555666666667777777788888888}"
COMPRESSION="${IBITUS_EROFS_COMPRESSION:-zstd}"
DRY_RUN=0
ROOTFS_DIR=""
OUT_DIR="${REPO_ROOT}/out"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--rootfs-dir DIR] [--out-dir DIR]

Builds a deterministic EROFS rootfs image and dm-verity hash tree.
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

case "${OUT_DIR}" in
    ""|"/"|"/bin"|"/bin/"*|"/boot"|"/boot/"*|"/dev"|"/dev/"*|"/etc"|"/etc/"*|"/lib"|"/lib/"*|"/lib64"|"/lib64/"*|"/proc"|"/proc/"*|"/root"|"/root/"*|"/sbin"|"/sbin/"*|"/sys"|"/sys/"*|"/usr"|"/usr/"*)
        echo "ERROR: refusing unsafe --out-dir path '${OUT_DIR}'" >&2
        exit 2
        ;;
esac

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
    echo "[dry-run] Would validate zero SUID/SGID, zero forbidden paths, zero broken symlinks, and zero file capabilities in rootfs"
    echo "[dry-run] Would execute: mkfs.erofs -z ${COMPRESSION} --all-root -T ${SOURCE_DATE_EPOCH} -U ${ROOTFS_UUID} ${EROFS_IMG} <rootfs_dir>"
    echo "[dry-run] Would execute: veritysetup format --data-block-size=4096 --hash-block-size=4096 --hash=sha256 --uuid=${ROOTFS_UUID} --salt=${VERITY_SALT} ${EROFS_IMG} ${VERITY_IMG} -> ${HASH_FILE}, ${VERITY_ENV}"
    echo "[dry-run] Would verify integrity with: veritysetup verify ${EROFS_IMG} ${VERITY_IMG} <root_hash>"
    exit 0
fi

if [ -z "${ROOTFS_DIR}" ] || [ ! -d "${ROOTFS_DIR}" ]; then
    echo "ERROR: --rootfs-dir must point to an existing staged rootfs directory" >&2
    exit 1
fi

for req in mkfs.erofs veritysetup python3 awk; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}' (build with toolchain/Dockerfile)" >&2
        exit 1
    fi
done

# Enforce zero SUID/SGID, zero forbidden shells/SSH/sudo (including symlinks),
# zero broken/escaping symlinks, and zero POSIX file capabilities (security.capability).
python3 - "${ROOTFS_DIR}" <<'PY'
import os
import stat
import sys

rootfs = os.path.realpath(sys.argv[1])
forbidden = (
    "bin/sh",
    "bin/bash",
    "bin/ash",
    "bin/dash",
    "usr/bin/sh",
    "usr/bin/bash",
    "usr/sbin/sshd",
    "usr/bin/ssh",
    "usr/bin/sudo",
    "usr/bin/su",
    "etc/passwd",
)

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


def audit_entry(path: str) -> None:
    st = os.lstat(path)
    if st.st_mode & (stat.S_ISUID | stat.S_ISGID):
        print(f"ERROR: SUID/SGID bit detected in staged rootfs {rootfs}: {path}", file=sys.stderr)
        raise SystemExit(1)
    if stat.S_ISLNK(st.st_mode):
        resolved = resolve_in_rootfs(path)
        if not resolved or not os.path.lexists(resolved):
            print(f"ERROR: broken or escaping symlink in staged rootfs: {path} -> {os.readlink(path)}", file=sys.stderr)
            raise SystemExit(1)
    if hasattr(os, "listxattr"):
        xattrs = os.listxattr(path, follow_symlinks=False)
        if "security.capability" in xattrs:
            print(f"ERROR: forbidden 'security.capability' xattr detected in staged rootfs: {path}", file=sys.stderr)
            raise SystemExit(1)


audit_entry(rootfs)
for dirpath, dirnames, filenames in os.walk(rootfs, followlinks=False):
    for name in sorted(dirnames) + sorted(filenames):
        audit_entry(os.path.join(dirpath, name))
PY

export TZ=UTC
export LC_ALL=C
export SOURCE_DATE_EPOCH

mkdir -p "${OUT_DIR}"
rm -f "${EROFS_IMG}" "${VERITY_IMG}" "${HASH_FILE}" "${VERITY_ENV}"
mkfs.erofs -z "${COMPRESSION}" --all-root -T "${SOURCE_DATE_EPOCH}" -U "${ROOTFS_UUID}" "${EROFS_IMG}" "${ROOTFS_DIR}"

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
