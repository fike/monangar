#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible hardened Linux 6.12 LTS KSPP kernel builder for IbitusOS PoC-1.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
if ! ibitus_validate_semver_version "IBITUS_KERNEL_VERSION" "${KERNEL_VERSION}" '^[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
    exit 2
fi
KERNEL_MAJOR="${KERNEL_VERSION%%.*}"
TARBALL_NAME="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/${TARBALL_NAME}"
SHA256SUMS_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/sha256sums.asc"

CACHE_DIR="${REPO_ROOT}/cache"
KSPP_CONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp.config"
KSPP_MOD_CONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp-signed-modules.config"
PINNED_SHA_FILE="${REPO_ROOT}/kernel/linux-6.12.sha256"
KERNEL_KEYRING="${REPO_ROOT}/kernel/keys/kernel-org-autosigner.gpg"
OUT_KERNEL="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
PROFILE="${IBITUS_KERNEL_PROFILE:-monolithic}"
DRY_RUN=0
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--force] [--profile monolithic|signed-modules] [--out PATH]

Verifies kernel.org PGP signature and repo-pinned SHA-256 checksum, configures,
and deterministically compiles Linux ${KERNEL_VERSION} LTS with the IbitusOS KSPP fragment.
  --profile monolithic      Default Horizon 1 profile (CONFIG_MODULES disabled).
  --profile signed-modules  Opt-in overlay for signed .ko sysext modules (fike/monangar#7);
                            requires IBITUS_MODULE_SIGNING_KEY pointing to a PEM signing key.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --profile)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "ERROR: --profile requires monolithic or signed-modules" >&2
                usage >&2
                exit 2
            fi
            PROFILE="$2"
            shift 2
            ;;
        --out)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "ERROR: --out requires a non-empty path argument" >&2
                usage >&2
                exit 2
            fi
            OUT_KERNEL="$2"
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

if ! ibitus_validate_safe_dir "--out" "${OUT_KERNEL}" "${REPO_ROOT}"; then
    exit 2
fi
if [ -d "${OUT_KERNEL}" ]; then
    echo "ERROR: --out path '${OUT_KERNEL}' is a directory" >&2
    exit 2
fi

TARBALL_PATH="${CACHE_DIR}/${TARBALL_NAME}"
SUMS_PATH="${CACHE_DIR}/sha256sums-${KERNEL_MAJOR}.x.asc"
SRC_DIR="${CACHE_DIR}/linux-${KERNEL_VERSION}"
BUILD_DIR="${CACHE_DIR}/build-linux-${KERNEL_VERSION}"
INPUTS_HASH_FILE="${OUT_KERNEL}.inputs.sha256"

case "${PROFILE}" in
    monolithic|signed-modules) ;;
    *)
        echo "ERROR: unsupported --profile '${PROFILE}' (expected monolithic or signed-modules)" >&2
        exit 2
        ;;
esac

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would verify ${TARBALL_NAME} PGP (${KERNEL_KEYRING}) + pinned SHA-256 (${PINNED_SHA_FILE}) in ${CACHE_DIR}"
    echo "[dry-run] Would configure x86_64_defconfig + ${KSPP_CONFIG} (profile=${PROFILE}) and verify all post-olddefconfig Kconfig directives"
    echo "[dry-run] Would build reproducible bzImage -> ${OUT_KERNEL}"
    exit 0
fi

for req in curl tar xz sha256sum gpgv python3 make gcc bc flex bison date awk pahole; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required kernel build tool '${req}'" >&2
        exit 1
    fi
done

for req_file in "${KSPP_CONFIG}" "${PINNED_SHA_FILE}" "${KERNEL_KEYRING}"; do
    if [ ! -s "${req_file}" ]; then
        echo "ERROR: missing required kernel input file at ${req_file}" >&2
        exit 1
    fi
done

MODULE_KEY_PATH=""
if [ "${PROFILE}" = "signed-modules" ]; then
    if [ ! -s "${KSPP_MOD_CONFIG}" ]; then
        echo "ERROR: missing signed-modules overlay fragment at ${KSPP_MOD_CONFIG}" >&2
        exit 1
    fi
    if [ -z "${IBITUS_MODULE_SIGNING_KEY:-}" ] || [ ! -s "${IBITUS_MODULE_SIGNING_KEY}" ]; then
        echo "ERROR: --profile signed-modules requires IBITUS_MODULE_SIGNING_KEY pointing to an existing PEM key" >&2
        exit 1
    fi
    MODULE_KEY_PATH="$(readlink -f "${IBITUS_MODULE_SIGNING_KEY}")"
fi

pinned_hash="$(awk -v file="${TARBALL_NAME}" '!/^[[:space:]]*(#|$)/ && $2 == file { print $1; exit }' "${PINNED_SHA_FILE}")"
if [ -z "${pinned_hash}" ] || ! [[ "${pinned_hash}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: missing or invalid pinned SHA-256 digest for ${TARBALL_NAME} in ${PINNED_SHA_FILE}" >&2
    exit 1
fi

export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
export TZ=UTC
export LC_ALL=C
export KBUILD_BUILD_TIMESTAMP
KBUILD_BUILD_TIMESTAMP="$(date -u -d "@${SOURCE_DATE_EPOCH}" '+%a %b %d %T UTC %Y')"
export KBUILD_BUILD_USER="ibitus"
export KBUILD_BUILD_HOST="monangar"
export KBUILD_BUILD_VERSION="1"

kspp_sha="$(sha256sum "${KSPP_CONFIG}" | awk '{print $1}')"
kspp_mod_sha="none"
mod_key_sha=""
if [ "${PROFILE}" = "signed-modules" ]; then
    kspp_mod_sha="$(sha256sum "${KSPP_MOD_CONFIG}" | awk '{print $1}')"
    mod_key_sha="$(sha256sum "${MODULE_KEY_PATH}" | awk '{print $1}')"
fi
gcc_ver="$(gcc --version | head -n 1)"
pahole_ver="$(pahole --version 2>/dev/null | head -n 1 || echo unknown)"
inputs_digest="$(
    {
        printf 'version=%s\nepoch=%s\ntarball=%s\nprofile=%s\nkspp=%s\nkspp_mod=%s\ngcc=%s\npahole=%s\nkcflags=%s\nkcppflags=%s\nllvm=%s\nllvm_ias=%s\ncc=%s\nld=%s\n' \
            "${KERNEL_VERSION}" "${SOURCE_DATE_EPOCH}" "${pinned_hash}" "${PROFILE}" "${kspp_sha}" "${kspp_mod_sha}" "${gcc_ver}" "${pahole_ver}" \
            "${KCFLAGS:-}" "${KCPPFLAGS:-}" "${LLVM:-}" "${LLVM_IAS:-}" "${CC:-}" "${LD:-}"
        if [ -n "${mod_key_sha}" ]; then
            printf 'module_key=%s\n' "${mod_key_sha}"
        fi
    } | sha256sum | awk '{print $1}'
)"

if [ "${FORCE}" -eq 0 ] && [ -s "${OUT_KERNEL}" ] && [ -s "${INPUTS_HASH_FILE}" ] && [ "$(cat "${INPUTS_HASH_FILE}")" = "${inputs_digest}" ]; then
    echo "Using cached kernel image (inputs hash verified): ${OUT_KERNEL}"
    exit 0
fi

WORK_DIR="$(mktemp -d)"
cleanup_work() {
    rm -rf "${WORK_DIR}"
}
trap cleanup_work EXIT

mkdir -p "${CACHE_DIR}" "$(dirname "${OUT_KERNEL}")"

VERIFIED_SUMS="${WORK_DIR}/sha256sums.verified"
use_cached_sums=0
if [ "${FORCE}" -eq 0 ] && [ -s "${SUMS_PATH}" ]; then
    if gpgv --keyring "${KERNEL_KEYRING}" --output "${VERIFIED_SUMS}" "${SUMS_PATH}" >/dev/null 2>&1; then
        cached_sums_hash="$(awk -v file="${TARBALL_NAME}" '$2 == file { print $1; exit }' "${VERIFIED_SUMS}")"
        if [ "${cached_sums_hash}" = "${pinned_hash}" ]; then
            use_cached_sums=1
        fi
    fi
fi

if [ "${use_cached_sums}" -eq 0 ]; then
    echo "==> Fetching kernel.org sha256sums.asc"
    sums_dl="${WORK_DIR}/sha256sums.asc"
    curl --proto '=https' --tlsv1.2 -fsSL "${SHA256SUMS_URL}" -o "${sums_dl}"
    if ! gpgv --keyring "${KERNEL_KEYRING}" --output "${VERIFIED_SUMS}" "${sums_dl}"; then
        echo "ERROR: PGP signature verification failed for ${SHA256SUMS_URL}" >&2
        exit 1
    fi
    mv -f "${sums_dl}" "${SUMS_PATH}"
fi

sums_hash="$(awk -v file="${TARBALL_NAME}" '$2 == file { print $1; exit }' "${VERIFIED_SUMS}")"
if [ -z "${sums_hash}" ] || [ "${sums_hash}" != "${pinned_hash}" ]; then
    echo "ERROR: verified sha256sums digest '${sums_hash:-none}' != pinned SHA-256 '${pinned_hash}' for ${TARBALL_NAME}" >&2
    exit 1
fi
echo "==> Verified kernel.org PGP signature and pinned SHA-256 (${pinned_hash})"

if [ ! -f "${TARBALL_PATH}" ] || ! printf '%s  %s\n' "${pinned_hash}" "${TARBALL_PATH}" | sha256sum -c - --status; then
    echo "==> Downloading ${KERNEL_URL}"
    tar_dl="${WORK_DIR}/${TARBALL_NAME}"
    curl --proto '=https' --tlsv1.2 -fsSL "${KERNEL_URL}" -o "${tar_dl}"
    mv -f "${tar_dl}" "${TARBALL_PATH}"
fi

echo "==> Verifying SHA-256 of ${TARBALL_NAME}"
printf '%s  %s\n' "${pinned_hash}" "${TARBALL_PATH}" | sha256sum -c -

SRC_STAMP="${SRC_DIR}/.verified-sha256"
if [ "${FORCE}" -eq 1 ] || [ ! -d "${SRC_DIR}" ] || [ "$(cat "${SRC_STAMP}" 2>/dev/null || true)" != "${pinned_hash}" ]; then
    case "${SRC_DIR}" in
        "${CACHE_DIR}/linux-"*) ;;
        *)
            echo "ERROR: refusing unexpected SRC_DIR '${SRC_DIR}'" >&2
            exit 1
            ;;
    esac
    echo "==> Extracting verified ${TARBALL_NAME} to ${SRC_DIR}"
    rm -rf "${SRC_DIR}"
    tar -xJf "${TARBALL_PATH}" -C "${CACHE_DIR}"
    printf '%s\n' "${pinned_hash}" > "${SRC_STAMP}"
fi

case "${BUILD_DIR}" in
    "${CACHE_DIR}/build-linux-"*) ;;
    *)
        echo "ERROR: refusing unexpected BUILD_DIR '${BUILD_DIR}'" >&2
        exit 1
        ;;
esac
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

echo "==> Configuring Linux ${KERNEL_VERSION} with x86_64_defconfig + ${KSPP_CONFIG} (profile=${PROFILE})"
make -C "${SRC_DIR}" O="${BUILD_DIR}" x86_64_defconfig
if [ "${PROFILE}" = "signed-modules" ]; then
    "${SRC_DIR}/scripts/kconfig/merge_config.sh" -m -O "${BUILD_DIR}" "${BUILD_DIR}/.config" "${KSPP_CONFIG}" "${KSPP_MOD_CONFIG}"
    "${SRC_DIR}/scripts/config" --file "${BUILD_DIR}/.config" --set-str MODULE_SIG_KEY "${MODULE_KEY_PATH}"
else
    "${SRC_DIR}/scripts/kconfig/merge_config.sh" -m -O "${BUILD_DIR}" "${BUILD_DIR}/.config" "${KSPP_CONFIG}"
fi
make -C "${SRC_DIR}" O="${BUILD_DIR}" olddefconfig

python3 - "${KSPP_CONFIG}" "${KSPP_MOD_CONFIG}" "${PROFILE}" "${BUILD_DIR}/.config" <<'PY'
import re
import sys

frag_path, mod_frag_path, profile, cfg_path = sys.argv[1:5]
with open(cfg_path, "r", encoding="utf-8") as fh:
    resolved_lines = set(fh.read().splitlines())

resolved_map = {}
for line in resolved_lines:
    if line.startswith("# ") and line.endswith(" is not set"):
        sym = line[2:-11]
        resolved_map[sym] = "n"
    elif line.startswith("CONFIG_") and "=" in line:
        sym, val = line.split("=", 1)
        resolved_map[sym] = val

set_re = re.compile(r"^(CONFIG_[A-Z0-9_]+)=(.+)$")
unset_re = re.compile(r"^# (CONFIG_[A-Z0-9_]+) is not set$")


def parse_fragment(path: str, target: dict[str, tuple[str, str]], errors: list[str]) -> None:
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line:
                continue
            m_unset = unset_re.match(line)
            if m_unset:
                target[m_unset.group(1)] = ("unset", line)
                continue
            if line.startswith("#"):
                continue
            m_set = set_re.match(line)
            if not m_set:
                errors.append(f"unrecognized Kconfig directive in {path}: {line!r}")
                continue
            target[m_set.group(1)] = ("set", line)


errors: list[str] = []
expected: dict[str, tuple[str, str]] = {}
parse_fragment(frag_path, expected, errors)
if profile == "signed-modules":
    parse_fragment(mod_frag_path, expected, errors)

for sym, (kind, line) in expected.items():
    if kind == "unset":
        cur = resolved_map.get(sym)
        if cur in ("y", "m"):
            errors.append(f"{sym}: expected disabled, got '{sym}={cur}'")
        elif line not in resolved_lines:
            # CONFIG_9P_FS depends on CONFIG_NET_9P and disappears from .config when NET_9P=n.
            if sym == "CONFIG_9P_FS" and resolved_map.get("CONFIG_NET_9P") in (None, "n") and cur is None:
                continue
            errors.append(f"{sym}: '{line}' was dropped or hidden by Kconfig dependencies")
    elif line not in resolved_lines:
        cur = resolved_map.get(sym, "<absent>")
        errors.append(f"{sym}: expected '{line}', resolved '{cur}'")

if errors:
    print("ERROR: post-olddefconfig Kconfig verification failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    raise SystemExit(1)

forbidden_post = [
    "CONFIG_SND",
    "CONFIG_SUNRPC",
    "CONFIG_SUNRPC_DEBUG",
    "CONFIG_IA32_EMULATION",
    "CONFIG_SLAB_MERGE_DEFAULT",
    "CONFIG_9P_FS",
    "CONFIG_NET_9P",
    "CONFIG_SECURITY_SELINUX",
    "CONFIG_NF_CONNTRACK_FTP",
    "CONFIG_NF_CONNTRACK_IRC",
    "CONFIG_NF_CONNTRACK_SIP",
    "CONFIG_X86_MSR",
    "CONFIG_X86_CPUID",
    "CONFIG_X86_IOPL_IOPERM",
    "CONFIG_MODIFY_LDT_SYSCALL",
    "CONFIG_BINFMT_MISC",
    "CONFIG_DEVPORT",
    "CONFIG_MEMCG_V1",
    "CONFIG_CPUSETS_V1",
    "CONFIG_CGROUP_DEBUG",
    "CONFIG_CGROUP_DEVICE",
    "CONFIG_CGROUP_NET_CLASSID",
    "CONFIG_NET_CLS_CGROUP",
    "CONFIG_CGROUP_NET_PRIO",
    "CONFIG_EARLY_PRINTK_USB",
    "CONFIG_EARLY_PRINTK_DBGP",
    "CONFIG_COREDUMP",
    "CONFIG_ELF_CORE",
    "CONFIG_KALLSYMS_ALL",
    "CONFIG_EFI_VARS_PSTORE",
]
if profile != "signed-modules":
    forbidden_post.append("CONFIG_MODULES")
for implied_off in forbidden_post:
    if resolved_map.get(implied_off) in ("y", "m"):
        print(f"ERROR: forbidden legacy option '{implied_off}={resolved_map[implied_off]}' enabled", file=sys.stderr)
        raise SystemExit(1)

print(f"PASS: all KSPP kernel config directives survived olddefconfig verbatim (profile={profile}).")
PY

if [ "${PROFILE}" = "monolithic" ] && [ -e "${BUILD_DIR}/certs/signing_key.pem" ]; then
    echo "ERROR: unexpected ephemeral module signing key found in ${BUILD_DIR}/certs/signing_key.pem" >&2
    exit 1
fi

if [ "${PROFILE}" = "signed-modules" ]; then
    echo "==> Compiling Linux ${KERNEL_VERSION} bzImage and signed modules using $(nproc) jobs"
    MOD_INSTALL_DIR="${WORK_DIR}/modules"
    mkdir -p "${MOD_INSTALL_DIR}"
    make -C "${SRC_DIR}" O="${BUILD_DIR}" -j"$(nproc)" bzImage modules
    make -C "${SRC_DIR}" O="${BUILD_DIR}" INSTALL_MOD_PATH="${MOD_INSTALL_DIR}" modules_install
    python3 - "${MOD_INSTALL_DIR}" <<'PY'
import glob, os, sys

mod_root = sys.argv[1]
magic = b"~Module signature appended~\n"
expected_mods = [
    "drivers/nvme/host/nvme-tcp.ko",
    "drivers/scsi/iscsi_tcp.ko",
    "drivers/md/dm-thin-pool.ko",
    "drivers/md/dm-snapshot.ko",
]
errors = []
for rel in expected_mods:
    hits = glob.glob(os.path.join(mod_root, "lib/modules/*/kernel", rel))
    if not hits:
        errors.append(f"missing expected CSI module: {rel}")
        continue
    path = hits[0]
    with open(path, "rb") as fh:
        fh.seek(max(0, os.path.getsize(path) - len(magic)))
        tail = fh.read()
    if tail != magic:
        errors.append(f"CSI module lacks kernel signature trailer: {path}")
if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    raise SystemExit(1)
print(f"PASS: verified {len(expected_mods)} signed CSI loadable modules.")
PY
else
    echo "==> Compiling Linux ${KERNEL_VERSION} bzImage using $(nproc) jobs"
    make -C "${SRC_DIR}" O="${BUILD_DIR}" -j"$(nproc)" bzImage
fi

cp -f "${BUILD_DIR}/arch/x86/boot/bzImage" "${OUT_KERNEL}"
printf '%s\n' "${inputs_digest}" > "${INPUTS_HASH_FILE}"
echo "Built hardened kernel image: ${OUT_KERNEL}"
