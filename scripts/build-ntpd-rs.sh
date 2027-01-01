#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Verifies pinned SHA-256 and cross-compiles static-pie musl ntpd-rs (NTS) binaries.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

NTPD_VERSION="${IBITUS_NTPD_RS_VERSION:-1.9.0}"
TARBALL_NAME="ntpd-rs-${NTPD_VERSION}.tar.gz"
TARBALL_URL="https://github.com/pendulum-project/ntpd-rs/archive/refs/tags/v${NTPD_VERSION}.tar.gz"
PINNED_SHA_FILE="${REPO_ROOT}/image/ntpd-rs.sha256"
CACHE_DIR="${REPO_ROOT}/cache"
OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
TARGET="x86_64-unknown-linux-musl"
DRY_RUN=0
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--force] [--cache-dir DIR] [--out-dir DIR]

Verifies the pinned SHA-256 of ntpd-rs v${NTPD_VERSION} and builds static-pie musl
ntp-daemon and ntp-ctl binaries (with NTS support) for the immutable IbitusOS rootfs.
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
        --force)
            FORCE=1
            shift
            ;;
        --cache-dir)
            require_arg "$@"
            CACHE_DIR="$2"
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

guard_safe_dir() {
    local label="$1"
    local dir_path="$2"
    if ! python3 - "${label}" "${dir_path}" "${REPO_ROOT}" <<'PY'
import os, sys

label, raw, repo_root = sys.argv[1], sys.argv[2], sys.argv[3]
if not raw or not raw.strip():
    raise SystemExit(f"ERROR: {label} must not be empty")
if ".." in raw.replace("\\", "/").split("/"):
    raise SystemExit(f"ERROR: refusing {label} containing '..': {raw}")
if os.path.islink(raw):
    raise SystemExit(f"ERROR: refusing symlink {label}: {raw}")
real = os.path.realpath(os.path.abspath(raw))
real_repo = os.path.realpath(repo_root)
home = os.path.realpath(os.path.expanduser("~"))
in_repo = real_repo not in ("/", home) and real.startswith(real_repo + os.sep)
blocked = {"/", home, real_repo, "/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc", "/root", "/sbin", "/sys", "/usr", "/var"}
if real in blocked or (not in_repo and any(real.startswith(b + os.sep) for b in blocked if b not in ("/", home, real_repo))):
    raise SystemExit(f"ERROR: refusing unsafe canonical {label} '{raw}' (resolved: '{real}')")
PY
    then
        exit 2
    fi
}

guard_safe_dir "--cache-dir" "${CACHE_DIR}"
guard_safe_dir "--out-dir" "${OUT_DIR}"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would verify ${TARBALL_NAME} SHA-256 against ${PINNED_SHA_FILE} in ${CACHE_DIR}"
    echo "[dry-run] Would cross-compile static-pie ${TARGET} ntp-daemon and ntp-ctl (NTS enabled)"
    echo "[dry-run] Would verify zero NEEDED shared libraries and install into ${OUT_DIR}"
    exit 0
fi

for req in cargo rustc musl-gcc curl tar sha256sum file readelf python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

if [ ! -f "${PINNED_SHA_FILE}" ]; then
    echo "ERROR: missing pinned checksum file '${PINNED_SHA_FILE}'" >&2
    exit 1
fi

EXPECTED_SHA="$(awk -v name="${TARBALL_NAME}" '$1 ~ /^[0-9a-f]{64}$/ && $2 == name { print $1; exit }' "${PINNED_SHA_FILE}")"
if [ -z "${EXPECTED_SHA}" ]; then
    echo "ERROR: no valid pinned SHA-256 entry for '${TARBALL_NAME}' in '${PINNED_SHA_FILE}'" >&2
    exit 1
fi

TARBALL_PATH="${CACHE_DIR}/${TARBALL_NAME}"
SRC_DIR="${CACHE_DIR}/ntpd-rs-${NTPD_VERSION}"
STAMP_FILE="${SRC_DIR}/.verified-sha256"
CACHED_DAEMON="${CACHE_DIR}/ntp-daemon-${NTPD_VERSION}-musl"
CACHED_CTL="${CACHE_DIR}/ntp-ctl-${NTPD_VERSION}-musl"
RUSTC_VER="$(rustc --version)"
NTPD_RUSTFLAGS="-C target-feature=+crt-static -C relocation-model=pie --remap-path-prefix=${SRC_DIR}=/build/ntpd-rs --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/build/cargo"
BUILD_STAMP="$(
    printf 'sha=%s\ntarget=%s\nrustc=%s\nrustflags=%s\n' \
        "${EXPECTED_SHA}" "${TARGET}" "${RUSTC_VER}" "${NTPD_RUSTFLAGS}" \
        | sha256sum | awk '{print $1}'
)"

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

mkdir -p "${CACHE_DIR}" "${OUT_DIR}"

if [ "${FORCE}" -eq 0 ] && [ -x "${CACHED_DAEMON}" ] && [ -x "${CACHED_CTL}" ] && [ -f "${CACHED_DAEMON}.sha256" ] && [ "$(cat "${CACHED_DAEMON}.sha256")" = "${BUILD_STAMP}" ]; then
    echo "Using cached static musl ntpd-rs v${NTPD_VERSION} binaries (build stamp verified): ${CACHE_DIR}"
else
    need_fetch=0
    if [ ! -f "${TARBALL_PATH}" ] || [ "${FORCE}" -eq 1 ]; then
        need_fetch=1
    elif ! printf '%s  %s\n' "${EXPECTED_SHA}" "${TARBALL_PATH}" | sha256sum -c - --status; then
        echo "[warn] Cached ${TARBALL_NAME} failed SHA-256 verification; re-fetching" >&2
        need_fetch=1
    fi
    if [ "${need_fetch}" -eq 1 ]; then
        echo "==> Fetching ${TARBALL_URL}"
        curl --proto '=https' --tlsv1.2 -fsSL "${TARBALL_URL}" -o "${WORK_DIR}/${TARBALL_NAME}"
        mv -f "${WORK_DIR}/${TARBALL_NAME}" "${TARBALL_PATH}"
    fi

    echo "==> Verifying SHA-256 of ${TARBALL_NAME}"
    printf '%s  %s\n' "${EXPECTED_SHA}" "${TARBALL_PATH}" | sha256sum -c -

    if [ ! -d "${SRC_DIR}" ] || [ ! -f "${STAMP_FILE}" ] || [ "$(cat "${STAMP_FILE}")" != "${EXPECTED_SHA}" ] || [ "${FORCE}" -eq 1 ]; then
        echo "==> Extracting verified ${TARBALL_NAME} to ${SRC_DIR}"
        rm -rf "${SRC_DIR}"
        mkdir -p "${SRC_DIR}"
        tar -xzf "${TARBALL_PATH}" -C "${SRC_DIR}" --strip-components=1
        printf '%s\n' "${EXPECTED_SHA}" > "${STAMP_FILE}"
    fi

    echo "==> Cross-compiling static-pie ntpd-rs v${NTPD_VERSION} (${TARGET})"
    (
        cd "${SRC_DIR}"
        env \
            CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=musl-gcc \
            CC_x86_64_unknown_linux_musl=musl-gcc \
            RUSTFLAGS="${NTPD_RUSTFLAGS}" \
            cargo build --release --locked --target "${TARGET}" -p ntpd --bin ntp-daemon --bin ntp-ctl
    )

    for bin in ntp-daemon ntp-ctl; do
        built="${SRC_DIR}/target/${TARGET}/release/${bin}"
        if [ ! -x "${built}" ]; then
            echo "ERROR: expected built binary missing at '${built}'" >&2
            exit 1
        fi
        if grep -q "(NEEDED)" < <(readelf -d "${built}"); then
            echo "ERROR: ${bin} unexpectedly links dynamic libraries:" >&2
            readelf -d "${built}" | grep "(NEEDED)" >&2
            exit 1
        fi
        echo "  verified static ELF: ${bin} -> $(file -b "${built}")"
    done

    install -m 0755 "${SRC_DIR}/target/${TARGET}/release/ntp-daemon" "${CACHED_DAEMON}"
    install -m 0755 "${SRC_DIR}/target/${TARGET}/release/ntp-ctl" "${CACHED_CTL}"
    printf '%s\n' "${BUILD_STAMP}" > "${CACHED_DAEMON}.sha256"
fi

install -m 0755 "${CACHED_DAEMON}" "${OUT_DIR}/ntp-daemon"
install -m 0755 "${CACHED_CTL}" "${OUT_DIR}/ntp-ctl"
echo "Installed static musl ntpd-rs v${NTPD_VERSION} binaries into ${OUT_DIR}"
