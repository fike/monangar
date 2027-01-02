#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Deterministically builds, verifies, and stages Monangar production release OS assets:
# EROFS + dm-verity rootfs, signed Slot A/B UKIs, zstd-compressed GPT A/B disk image,
# signed UEFI installer UKI/ISO/iPXE media, RFC 6979-signed PCR policy, and public UEFI cert
# (fike/monangar#46).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TAG=""
OUT_DIR=""
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"
UEFI_KEY="${IBITUS_UEFI_KEY:-}"
UEFI_CERT="${IBITUS_UEFI_CERT:-}"
PCR_POLICY_KEY="${IBITUS_PCR_POLICY_KEY_DER:-}"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1765641600}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
NTPD_VERSION="${IBITUS_NTPD_RS_VERSION:-1.9.0}"
REQUIRE_UEFI_KEY=0
REQUIRE_RELEASE_KEYS=0
OFFLINE=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") --tag <vX.Y.Z> [--out <DIR>] [options]

Builds deterministic production-profile Monangar release image assets into <DIR>:
  monangar-<TAG>-rootfs.{erofs,verity,verity.env}
  monangar-<TAG>-slot-{a,b}.efi
  monangar-<TAG>-disk-x86_64.img.zst
  monangar-<TAG>-installer-x86_64.{efi,iso,ipxe}
  monangar-<TAG>-pcr-policy.json
  monangar-<TAG>-uefi-signing.crt

Options:
  --tag <vX.Y.Z>            Release SemVer tag (required)
  --out <DIR>               Output directory (required unless --dry-run)
  --ibitus-os-dir <DIR>     Path to sibling ibitus-os checkout (default: ../ibitus-os)
  --uefi-key <PATH>         Non-snakeoil UEFI Secure Boot private key (env: IBITUS_UEFI_KEY)
  --uefi-cert <PATH>        Matching UEFI Secure Boot X.509 cert (env: IBITUS_UEFI_CERT)
  --pcr-policy-key <PATH>   ECDSA P-256 PKCS#8 DER PCR policy key (env: IBITUS_PCR_POLICY_KEY_DER)
  --source-date-epoch SECS  Reproducible build timestamp (default: 1765641600)
  --require-uefi-key        Fail closed if --uefi-key/--uefi-cert are omitted
  --require-release-keys    Fail closed if --uefi-key/--uefi-cert or --pcr-policy-key are omitted
  --offline                 Require cached kernel/ntpd-rs/crates (no network access)
  --dry-run                 Validate inputs and print planned build steps without building
  -h, --help                Show this help message
EOF
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: ${1} requires a non-empty argument" >&2
        usage >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tag) require_arg "$@"; TAG="$2"; shift 2 ;;
        --out) require_arg "$@"; OUT_DIR="$2"; shift 2 ;;
        --ibitus-os-dir) require_arg "$@"; IBITUS_OS_DIR="$2"; shift 2 ;;
        --uefi-key) require_arg "$@"; UEFI_KEY="$2"; shift 2 ;;
        --uefi-cert) require_arg "$@"; UEFI_CERT="$2"; shift 2 ;;
        --pcr-policy-key) require_arg "$@"; PCR_POLICY_KEY="$2"; shift 2 ;;
        --source-date-epoch) require_arg "$@"; SOURCE_DATE_EPOCH="$2"; shift 2 ;;
        --require-uefi-key) REQUIRE_UEFI_KEY=1; shift ;;
        --require-release-keys) REQUIRE_UEFI_KEY=1; REQUIRE_RELEASE_KEYS=1; shift ;;
        --offline) OFFLINE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
    esac
done

if [ -z "$TAG" ]; then
    echo "ERROR: --tag <vX.Y.Z> is required" >&2
    usage >&2
    exit 2
fi
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
    echo "ERROR: invalid release tag '${TAG}' (expected vX.Y.Z[...])" >&2
    exit 2
fi
if ! [[ "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]]; then
    echo "ERROR: invalid --source-date-epoch '${SOURCE_DATE_EPOCH}'" >&2
    exit 2
fi
if ! ibitus_validate_semver_version "IBITUS_KERNEL_VERSION" "${KERNEL_VERSION}" '^[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
    exit 2
fi
if ! ibitus_validate_semver_version "IBITUS_NTPD_RS_VERSION" "${NTPD_VERSION}" '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$'; then
    exit 2
fi

if [ -n "$OUT_DIR" ]; then
    if ! ibitus_validate_safe_dir "--out" "${OUT_DIR}" "${REPO_ROOT}" --allow-tmp; then
        exit 2
    fi
fi

# Reject snakeoil paths immediately (even in --dry-run).
if [ -n "$UEFI_KEY" ] && [[ "${UEFI_KEY,,}" == *snakeoil* ]]; then
    echo "ERROR: refusing snakeoil UEFI signing key path: '${UEFI_KEY}'" >&2
    exit 1
fi
if [ -n "$UEFI_CERT" ] && [[ "${UEFI_CERT,,}" == *snakeoil* ]]; then
    echo "ERROR: refusing snakeoil UEFI signing certificate path: '${UEFI_CERT}'" >&2
    exit 1
fi
if { [ -n "$UEFI_KEY" ] && [ -z "$UEFI_CERT" ]; } || { [ -z "$UEFI_KEY" ] && [ -n "$UEFI_CERT" ]; }; then
    echo "ERROR: --uefi-key and --uefi-cert must be provided together" >&2
    exit 2
fi
if [ "$REQUIRE_UEFI_KEY" -eq 1 ] && [ -z "$UEFI_KEY" ]; then
    echo "ERROR: --require-uefi-key requires institutional IBITUS_UEFI_KEY and IBITUS_UEFI_CERT" >&2
    exit 1
fi
if [ "$REQUIRE_RELEASE_KEYS" -eq 1 ] && [ -z "$PCR_POLICY_KEY" ]; then
    echo "ERROR: --require-release-keys requires institutional IBITUS_PCR_POLICY_KEY_DER" >&2
    exit 1
fi

OS_VERSION="${TAG#v}"
PREFIX="monangar-${TAG}"
INSTALLER_EFI_NAME="${PREFIX}-installer-x86_64.efi"

if [ "$DRY_RUN" -eq 1 ]; then
    target_out="${OUT_DIR:-<out>}"
    echo "[dry-run] tag=${TAG} os_version=${OS_VERSION} out=${target_out} offline=${OFFLINE} require_uefi_key=${REQUIRE_UEFI_KEY} source_date_epoch=${SOURCE_DATE_EPOCH}"
    echo "[dry-run] Would verify zero dev/test Cargo features in ibitus-os musl release graph and compile static-pie daemons + storage-utils"
    echo "[dry-run] Would stage strict production 7-Cotis rootfs (zero dev escape hatches, zero snakeoil) -> EROFS + dm-verity"
    echo "[dry-run] Would build & deterministically sign ${PREFIX}-slot-{a,b}.efi, ${PREFIX}-pcr-policy.json (RFC 6979), and ${PREFIX}-disk-x86_64.img.zst"
    echo "[dry-run] Would build & verify ${INSTALLER_EFI_NAME}, ${PREFIX}-installer-x86_64.iso, ${PREFIX}-installer-x86_64.ipxe, and ${PREFIX}-uefi-signing.crt"
    exit 0
fi

if [ -z "$OUT_DIR" ]; then
    echo "ERROR: --out <DIR> is required unless --dry-run is set" >&2
    usage >&2
    exit 2
fi

if [ ! -d "$IBITUS_OS_DIR" ]; then
    echo "ERROR: ibitus-os workspace not found at '${IBITUS_OS_DIR}'" >&2
    exit 1
fi

for req in cargo musl-gcc openssl python3 sfdisk mkfs.ext4 mkfs.vfat mmd mcopy mkfs.erofs veritysetup sbsign sbattach sbverify zstd sha256sum; do
    if ! command -v "$req" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done
if [ ! -x /usr/bin/ukify ]; then
    echo "ERROR: /usr/bin/ukify is required to build UKIs" >&2
    exit 1
fi

export SOURCE_DATE_EPOCH
export TZ=UTC
export LC_ALL=C

mkdir -p "$OUT_DIR"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

KEYS_DIR="${WORK_DIR}/keys"
mkdir -p "$KEYS_DIR"
chmod 700 "$KEYS_DIR"

# Validate or generate non-snakeoil UEFI Secure Boot keypair (private key never leaves WORK_DIR).
if [ -n "$UEFI_KEY" ]; then
    if ! UEFI_KEY_USE="$(ibitus_reject_symlink_path "--uefi-key" "$UEFI_KEY")"; then
        exit 1
    fi
    if ! UEFI_CERT_USE="$(ibitus_reject_symlink_path "--uefi-cert" "$UEFI_CERT")"; then
        exit 1
    fi
    if [ ! -f "$UEFI_KEY_USE" ] || [ ! -f "$UEFI_CERT_USE" ]; then
        echo "ERROR: --uefi-key and --uefi-cert must be existing regular files" >&2
        exit 1
    fi
    cert_subj="$(openssl x509 -in "$UEFI_CERT_USE" -noout -subject -issuer 2>/dev/null || true)"
    if [[ "${cert_subj,,}" == *snakeoil* ]]; then
        echo "ERROR: refusing snakeoil UEFI certificate (${cert_subj})" >&2
        exit 1
    fi
    if [ -f /usr/share/ovmf/PkKek-1-snakeoil.pem ]; then
        snake_der="${WORK_DIR}/snake.der"
        cert_der="${WORK_DIR}/cert.der"
        openssl x509 -in /usr/share/ovmf/PkKek-1-snakeoil.pem -outform DER -out "$snake_der" 2>/dev/null
        openssl x509 -in "$UEFI_CERT_USE" -outform DER -out "$cert_der" 2>/dev/null
        if cmp -s "$snake_der" "$cert_der"; then
            echo "ERROR: refusing OVMF PkKek-1-snakeoil certificate contents" >&2
            exit 1
        fi
    fi
    pub_from_cert="$(openssl x509 -in "$UEFI_CERT_USE" -pubkey -noout 2>/dev/null)"
    pub_from_key="$(openssl pkey -in "$UEFI_KEY_USE" -pubout 2>/dev/null)"
    if [ "$pub_from_cert" != "$pub_from_key" ]; then
        echo "ERROR: --uefi-key does not match --uefi-cert public key" >&2
        exit 1
    fi
else
    echo "[warn] IBITUS_UEFI_KEY/IBITUS_UEFI_CERT not provided; generating ephemeral non-snakeoil ECDSA P-256 verification keypair (cleaned on exit)" >&2
    UEFI_KEY_USE="${KEYS_DIR}/uefi.key"
    UEFI_CERT_USE="${KEYS_DIR}/uefi.crt"
    openssl ecparam -name prime256v1 -genkey -noout -out "$UEFI_KEY_USE" 2>/dev/null
    chmod 600 "$UEFI_KEY_USE"
    openssl req -new -x509 -sha256 -days 365 -key "$UEFI_KEY_USE" \
        -subj "/CN=IbitusOS Ephemeral Verification Signing Cert" \
        -addext "basicConstraints = critical, CA:FALSE" \
        -addext "keyUsage = critical, digitalSignature" \
        -out "$UEFI_CERT_USE" 2>/dev/null
fi

# Validate or generate ECDSA P-256 PKCS#8 DER PCR policy authority key.
PCR_KEY_DER="${KEYS_DIR}/pcr-policy.pk8.der"
PCR_KEY_PEM="${KEYS_DIR}/pcr-policy.pem"
PCR_PUB_PEM="${KEYS_DIR}/pcr-policy.pub.pem"
if [ -n "$PCR_POLICY_KEY" ]; then
    if ! pcr_in="$(ibitus_reject_symlink_path "--pcr-policy-key" "$PCR_POLICY_KEY")"; then
        exit 1
    fi
    if [ ! -f "$pcr_in" ]; then
        echo "ERROR: --pcr-policy-key must be an existing regular file: '${PCR_POLICY_KEY}'" >&2
        exit 1
    fi
    cp -f "$pcr_in" "$PCR_KEY_DER"
    chmod 600 "$PCR_KEY_DER"
    openssl pkcs8 -inform DER -in "$PCR_KEY_DER" -nocrypt -out "$PCR_KEY_PEM" 2>/dev/null
    chmod 600 "$PCR_KEY_PEM"
else
    echo "[warn] IBITUS_PCR_POLICY_KEY_DER not provided; generating ephemeral ECDSA P-256 PCR policy key (cleaned on exit)" >&2
    openssl ecparam -name prime256v1 -genkey -noout -out "$PCR_KEY_PEM" 2>/dev/null
    chmod 600 "$PCR_KEY_PEM"
    openssl pkcs8 -topk8 -nocrypt -in "$PCR_KEY_PEM" -outform DER -out "$PCR_KEY_DER" 2>/dev/null
    chmod 600 "$PCR_KEY_DER"
fi
openssl pkey -in "$PCR_KEY_PEM" -pubout -out "$PCR_PUB_PEM" 2>/dev/null

CACHE_DIR="${REPO_ROOT}/cache"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
NTPD_OUT_DIR="${WORK_DIR}/ntpd-rs"
STORAGE_UTILS_DIR="${WORK_DIR}/storage-utils"

echo "==> [release-images] Step 1/7: Ensuring verified kernel & static musl ntpd-rs"
if [ "$OFFLINE" -eq 1 ]; then
    if [ ! -s "$KERNEL_IMG" ] || [ ! -s "${KERNEL_IMG}.inputs.sha256" ]; then
        echo "ERROR: --offline set but cached kernel missing at ${KERNEL_IMG}" >&2
        exit 1
    fi
    if [ ! -x "${CACHE_DIR}/ntp-daemon-${NTPD_VERSION}-musl" ] \
        || [ ! -x "${CACHE_DIR}/ntp-ctl-${NTPD_VERSION}-musl" ] \
        || [ ! -f "${CACHE_DIR}/ntp-daemon-${NTPD_VERSION}-musl.sha256" ]; then
        echo "ERROR: --offline set but cached ntpd-rs v${NTPD_VERSION} binaries missing in ${CACHE_DIR}" >&2
        exit 1
    fi
fi
"${SCRIPT_DIR}/build-kernel.sh" --out "$KERNEL_IMG"
"${SCRIPT_DIR}/build-ntpd-rs.sh" --cache-dir "$CACHE_DIR" --out-dir "$NTPD_OUT_DIR"

echo "==> [release-images] Step 2/7: Guarding Cargo features and building ibitus-os musl daemons + storage-utils"
cargo_args=(--locked)
if [ "$OFFLINE" -eq 1 ]; then
    cargo_args+=(--offline)
fi
(
    cd "$IBITUS_OS_DIR"
    forbidden_re='synthetic-telemetry|test-mocks|test-hooks'
    if cargo tree -e features,no-dev "${cargo_args[@]}" \
        --target x86_64-unknown-linux-musl \
        -p ipisd -p oquenad -p pisasud -p arond -p pisand -p ocad -p maiand \
        | grep -E "$forbidden_re"; then
        echo "ERROR: forbidden test feature detected in ibitus-os musl release dependency graph" >&2
        exit 1
    fi
    CC_x86_64_unknown_linux_musl=musl-gcc cargo build --release "${cargo_args[@]}" \
        --target x86_64-unknown-linux-musl \
        -p ipisd -p oquenad -p pisasud -p arond -p pisand -p ocad -p maiand
    cargo build --release "${cargo_args[@]}" -p ipisd --bin ibitus-cryptsetup
)

TARGET_ROOT="${CARGO_TARGET_DIR:-${IBITUS_OS_DIR}/target}"
MUSL_DIR="${TARGET_ROOT}/x86_64-unknown-linux-musl/release"
HOST_CRYPTSETUP="${TARGET_ROOT}/release/ibitus-cryptsetup"

"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "$STORAGE_UTILS_DIR"

echo "==> [release-images] Step 3/7: Staging strict production 7-Cotis rootfs (zero dev escape hatches)"
ROOTFS_DIR="${WORK_DIR}/rootfs"
mkdir -p \
    "${ROOTFS_DIR}/usr/libexec/ibitus" \
    "${ROOTFS_DIR}/usr/sbin" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/usr/lib/ibitus/trust" \
    "${ROOTFS_DIR}/boot/efi" \
    "${ROOTFS_DIR}/var/lib/ibitus" \
    "${ROOTFS_DIR}/etc" \
    "${ROOTFS_DIR}/proc" \
    "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/run" \
    "${ROOTFS_DIR}/tmp"

for bin in ipisd oquenad pisasud pisand arond ocad maiand; do
    install -m 0755 "${MUSL_DIR}/${bin}" "${ROOTFS_DIR}/usr/libexec/ibitus/${bin}"
done
install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-daemon"
install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-ctl"

install -m 0755 "${MUSL_DIR}/ibitus-cryptsetup" "${ROOTFS_DIR}/usr/sbin/cryptsetup"
for util in ibitus-dm-crypt losetup veritysetup blkdiscard ibitus-partprobe; do
    install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${ROOTFS_DIR}/usr/sbin/${util}"
done

cat > "${ROOTFS_DIR}/etc/os-release" <<EOF
NAME="IbitusOS"
ID=ibitusos
VERSION_ID="${OS_VERSION}"
PRETTY_NAME="IbitusOS ${OS_VERSION}"
EOF

cat > "${ROOTFS_DIR}/usr/lib/ibitus/ntp.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
[observability]
log-level = "warn"
observation-path = "/run/ibitus/ntp-daemon/observe"
observation-permissions = 0o660

[synchronization]
minimum-agreeing-sources = 1

[[source]]
mode = "nts"
address = "time.cloudflare.com:4460"

[[source]]
mode = "nts"
address = "nts.netnod.se:4460"
EOF

cat > "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" <<EOF
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

[[cotes]]
name = "pisand"
exec_path = "/usr/libexec/ibitus/pisand"
args = ["--uds", "/run/ibitus/pisand/pisand.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus"]
memory_max_bytes = 67108864
pids_max = 64
restart_on_failure = true
uid = 1004
gid = 1004
supplementary_gids = [1000, 1010]
capabilities = ["CAP_NET_ADMIN"]
ready_path = "/run/ibitus/pisand/pisand.sock"

[[cotes]]
name = "ntp-daemon"
exec_path = "/usr/libexec/ibitus/ntp-daemon"
args = ["-c", "/usr/lib/ibitus/ntp.toml"]
memory_max_bytes = 67108864
pids_max = 64
restart_on_failure = true
uid = 1007
gid = 1007
supplementary_gids = [1000, 1010]
capabilities = ["CAP_SYS_TIME"]
after = ["pisand"]
ready_path = "/run/ibitus/ntp-daemon/observe"

[[cotes]]
name = "arond"
exec_path = "/usr/libexec/ibitus/arond"
args = [
    "--uds", "/run/ibitus/arond/arond.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--tpmrm", "/dev/tpmrm0",
    "--ca-cert", "/var/lib/ibitus/certs/ca.pem",
    "--svid-cert", "/var/lib/ibitus/arond/svid.pem",
    "--svid-key-mode", "0640",
    "--svid-status-path", "/run/ibitus/arond/svid-status.json",
    "--state-dir", "/var/lib/ibitus",
    "--trust-domain", "ibitus.internal",
    "--gateway-peer-uid", "1001",
    "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl",
    "--ntp-config", "/usr/lib/ibitus/ntp.toml",
    "--require-nts",
]
memory_max_bytes = 67108864
pids_max = 64
restart_on_failure = true
uid = 1002
gid = 1002
supplementary_gids = [1000, 1010]
capabilities = []
after = ["pisand", "ntp-daemon"]
ready_path = "/run/ibitus/arond/arond.sock"

[[cotes]]
name = "pisasud"
exec_path = "/usr/libexec/ibitus/pisasud"
args = ["--uds", "/run/ibitus/pisasud/pisasud.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--os-version", "${OS_VERSION}", "--verity-root-hash", "auto", "--power-request-path", "/run/ibitus/power-pisasud/power.request", "--esp-linux-dir", "/boot/efi/EFI/Linux"]
memory_max_bytes = 67108864
pids_max = 64
restart_on_failure = true
uid = 1003
gid = 1003
supplementary_gids = [1000, 1010]
capabilities = ["CAP_SYS_ADMIN", "CAP_MKNOD"]
ready_path = "/run/ibitus/pisasud/pisasud.sock"

[[cotes]]
name = "ocad"
exec_path = "/usr/libexec/ibitus/ocad"
args = ["--uds", "/run/ibitus/ocad/ocad.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--cgroup-root", "/sys/fs/cgroup", "--audit-log", "/run/ibitus/audit/events.jsonl"]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1006
gid = 1006
supplementary_gids = [1000, 1010]
capabilities = ["CAP_SYS_ADMIN", "CAP_SETUID", "CAP_SETGID", "CAP_SETPCAP"]
ready_path = "/run/ibitus/ocad/ocad.sock"

[[cotes]]
name = "maiand"
exec_path = "/usr/libexec/ibitus/maiand"
args = ["--uds", "/run/ibitus/maiand/maiand.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--audit-log", "/run/ibitus/audit/events.jsonl", "--kmsg-path", "/dev/kmsg"]
memory_max_bytes = 67108864
pids_max = 64
restart_on_failure = true
uid = 1005
gid = 1005
supplementary_gids = [1000, 1010]
capabilities = ["CAP_SYSLOG"]
ready_path = "/run/ibitus/maiand/maiand.sock"

[[cotes]]
name = "oquenad"
exec_path = "/usr/libexec/ibitus/oquenad"
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/var/lib/ibitus/certs/ca.pem", "--server-cert", "/var/lib/ibitus/oquenad/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--reset-request-path", "/run/ibitus/power/reset.request", "--require-pq", "true"]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1001
gid = 1001
supplementary_gids = [1000, 1010]
capabilities = []
after = ["arond", "pisand", "pisasud", "ocad", "maiand"]
EOF

chmod 0644 "${ROOTFS_DIR}/etc/os-release" "${ROOTFS_DIR}/usr/lib/ibitus/ntp.toml" "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml"
chmod -R u-s,g-s,go-w "$ROOTFS_DIR"
find "$ROOTFS_DIR" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

echo "==> [release-images] Step 4/7: Packing deterministic EROFS + dm-verity rootfs (strict audit)"
EROFS_DIR="${WORK_DIR}/erofs"
"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "$ROOTFS_DIR" --out-dir "$EROFS_DIR"

echo "==> [release-images] Step 5/7: Building Slot A/B UKIs (Pass 1) & RFC 6979-deterministic PCR policy"
UKI_PASS1="${WORK_DIR}/uki-pass1"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --prod-profile \
    --os-version "$OS_VERSION" \
    --extra-cmdline "" \
    --kernel "$KERNEL_IMG" \
    --erofs "${EROFS_DIR}/ibitus-rootfs.erofs" \
    --verity "${EROFS_DIR}/ibitus-rootfs.verity" \
    --verity-env "${EROFS_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "$UEFI_KEY_USE" \
    --uefi-cert "$UEFI_CERT_USE" \
    --source-date-epoch "$SOURCE_DATE_EPOCH" \
    --out-dir "$UKI_PASS1"

PCR_POLICY_OUT="${WORK_DIR}/pcr-policy.json"
"$HOST_CRYPTSETUP" sign-pcr-policy \
    --key-pkcs8-der "$PCR_KEY_DER" \
    --key-id "ibitus-release-${TAG}" \
    --uki "slot-a=${UKI_PASS1}/ibitus-slot-a.efi" \
    --uki "slot-b=${UKI_PASS1}/ibitus-slot-b.efi" \
    --out "$PCR_POLICY_OUT"

# Re-sign every PCR policy entry with RFC 6979 deterministic ECDSA P-256 nonces and verify.
python3 - "$PCR_POLICY_OUT" "$PCR_KEY_PEM" "$PCR_PUB_PEM" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

policy_path, key_pem, pub_pem = sys.argv[1:4]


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


def der_len(n: int) -> bytes:
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der_int(raw32: bytes) -> bytes:
    trimmed = raw32.lstrip(b"\x00") or b"\x00"
    if trimmed[0] & 0x80:
        trimmed = b"\x00" + trimmed
    return b"\x02" + der_len(len(trimmed)) + trimmed


with open(policy_path, "r", encoding="utf-8") as fh:
    bundle = json.load(fh)

for entry in bundle["entries"]:
    msg = bytes.fromhex(entry["approved_policy_hex"]) + entry["policy_ref"].encode("utf-8")
    der_sig = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sigopt", "nonce-type:1", "-sign", key_pem],
        input=msg,
        capture_output=True,
        check=True,
    ).stdout
    tag, seq_off, _, seq_end = read_tlv(der_sig, 0)
    if tag != 0x30:
        raise SystemExit(f"ERROR: expected ASN.1 SEQUENCE in ECDSA signature, got {tag:#x}")
    r_tag, r_off, r_len, nxt = read_tlv(der_sig, seq_off)
    s_tag, s_off, s_len, s_end = read_tlv(der_sig, nxt)
    if r_tag != 0x02 or s_tag != 0x02 or s_end != seq_end:
        raise SystemExit("ERROR: malformed ASN.1 ECDSA (r, s) signature")
    r_bytes = int.from_bytes(der_sig[r_off : r_off + r_len], "big").to_bytes(32, "big")
    s_bytes = int.from_bytes(der_sig[s_off : s_off + s_len], "big").to_bytes(32, "big")
    entry["sig_r_hex"] = r_bytes.hex()
    entry["sig_s_hex"] = s_bytes.hex()

    # Verify re-encoded signature against the public key.
    verify_der = der_int(r_bytes) + der_int(s_bytes)
    verify_der = b"\x30" + der_len(len(verify_der)) + verify_der
    fd, tmp_sig = tempfile.mkstemp(prefix="ibitus-pcr-sig-", suffix=".der")
    os.close(fd)
    try:
        with open(tmp_sig, "wb") as sfh:
            sfh.write(verify_der)
        subprocess.run(
            ["openssl", "dgst", "-sha256", "-verify", pub_pem, "-signature", tmp_sig],
            input=msg,
            check=True,
            stdout=subprocess.DEVNULL,
        )
    finally:
        if os.path.exists(tmp_sig):
            os.unlink(tmp_sig)

with open(policy_path, "w", encoding="utf-8") as fh:
    json.dump(bundle, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY

echo "==> [release-images] Step 6/7: Building deterministic GPT A/B disk image (Pass 2) & installer ISO/UKI/iPXE"
DISK_OUT="${WORK_DIR}/disk-out"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --prod-profile \
    --os-version "$OS_VERSION" \
    --pcr-policy "$PCR_POLICY_OUT" \
    --extra-cmdline "" \
    --kernel "$KERNEL_IMG" \
    --erofs "${EROFS_DIR}/ibitus-rootfs.erofs" \
    --verity "${EROFS_DIR}/ibitus-rootfs.verity" \
    --verity-env "${EROFS_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "$UEFI_KEY_USE" \
    --uefi-cert "$UEFI_CERT_USE" \
    --source-date-epoch "$SOURCE_DATE_EPOCH" \
    --out-dir "$DISK_OUT"

for slot_efi in ibitus-slot-a.efi ibitus-slot-b.efi; do
    h1="$(sha256sum "${UKI_PASS1}/${slot_efi}" | awk '{print $1}')"
    h2="$(sha256sum "${DISK_OUT}/${slot_efi}" | awk '{print $1}')"
    if [ "$h1" != "$h2" ]; then
        echo "ERROR: Pass 2 ${slot_efi} diverged from Pass 1 (${h1} != ${h2})" >&2
        exit 1
    fi
done

EMPTY_STATE_DIR="${WORK_DIR}/empty-state"
mkdir -p "$EMPTY_STATE_DIR"
find "$EMPTY_STATE_DIR" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
STATE_EXT4="${WORK_DIR}/state.ext4"
truncate -s 32M "$STATE_EXT4"
E2FSPROGS_FAKE_TIME="${SOURCE_DATE_EPOCH}" mkfs.ext4 -q -F \
    -U 66666666-7777-4888-8999-aaaaaaaaaaaa \
    -E "hash_seed=66666666-7777-4888-8999-aaaaaaaaaaaa,root_owner=0:0" \
    -O ^orphan_file,^metadata_csum_seed \
    -L ibitus-state \
    -d "$EMPTY_STATE_DIR" \
    "$STATE_EXT4" >/dev/null

INSTALLER_OUT="${WORK_DIR}/installer-out"
"${SCRIPT_DIR}/build-installer-media.sh" \
    --os-version "$OS_VERSION" \
    --efi-name "$INSTALLER_EFI_NAME" \
    --kernel "$KERNEL_IMG" \
    --installer-bin "${MUSL_DIR}/ibitus-install" \
    --partprobe-bin "${STORAGE_UTILS_DIR}/ibitus-partprobe" \
    --erofs "${EROFS_DIR}/ibitus-rootfs.erofs" \
    --verity "${EROFS_DIR}/ibitus-rootfs.verity" \
    --verity-env "${EROFS_DIR}/ibitus-rootfs.verity.env" \
    --state-ext4 "$STATE_EXT4" \
    --pcr-policy "$PCR_POLICY_OUT" \
    --slot-a-uki "${DISK_OUT}/ibitus-slot-a.efi" \
    --slot-b-uki "${DISK_OUT}/ibitus-slot-b.efi" \
    --uefi-key "$UEFI_KEY_USE" \
    --uefi-cert "$UEFI_CERT_USE" \
    --luks-iterations 100000 \
    --extra-cmdline "" \
    --source-date-epoch "$SOURCE_DATE_EPOCH" \
    --out-dir "$INSTALLER_OUT"

echo "==> [release-images] Step 7/7: Staging assets into ${OUT_ABS} and running post-pack verification"
install -m 0644 "${EROFS_DIR}/ibitus-rootfs.erofs" "${OUT_ABS}/${PREFIX}-rootfs.erofs"
install -m 0644 "${EROFS_DIR}/ibitus-rootfs.verity" "${OUT_ABS}/${PREFIX}-rootfs.verity"
install -m 0644 "${EROFS_DIR}/ibitus-rootfs.verity.env" "${OUT_ABS}/${PREFIX}-rootfs.verity.env"
install -m 0644 "${DISK_OUT}/ibitus-slot-a.efi" "${OUT_ABS}/${PREFIX}-slot-a.efi"
install -m 0644 "${DISK_OUT}/ibitus-slot-b.efi" "${OUT_ABS}/${PREFIX}-slot-b.efi"
zstd -T1 -3 -q -f "${DISK_OUT}/ibitus-disk.img" -o "${OUT_ABS}/${PREFIX}-disk-x86_64.img.zst"
install -m 0644 "${INSTALLER_OUT}/${INSTALLER_EFI_NAME}" "${OUT_ABS}/${PREFIX}-installer-x86_64.efi"
install -m 0644 "${INSTALLER_OUT}/ibitus-installer.iso" "${OUT_ABS}/${PREFIX}-installer-x86_64.iso"
install -m 0644 "${INSTALLER_OUT}/ibitus-installer.ipxe" "${OUT_ABS}/${PREFIX}-installer-x86_64.ipxe"
install -m 0644 "$PCR_POLICY_OUT" "${OUT_ABS}/${PREFIX}-pcr-policy.json"
install -m 0644 "$UEFI_CERT_USE" "${OUT_ABS}/${PREFIX}-uefi-signing.crt"

# Fail-closed post-pack signature, dm-verity, and zero-private-key verification.
for efi in "${PREFIX}-slot-a.efi" "${PREFIX}-slot-b.efi" "${PREFIX}-installer-x86_64.efi"; do
    sbverify --cert "${OUT_ABS}/${PREFIX}-uefi-signing.crt" "${OUT_ABS}/${efi}" >/dev/null
done
root_hash="$(awk -F= '/^ROOT_HASH=/{print $2; exit}' "${OUT_ABS}/${PREFIX}-rootfs.verity.env")"
veritysetup verify \
    "${OUT_ABS}/${PREFIX}-rootfs.erofs" \
    "${OUT_ABS}/${PREFIX}-rootfs.verity" \
    "$root_hash" >/dev/null

python3 - "$OUT_ABS" "$PREFIX" <<'PY'
import os
import re
import sys

out_dir, prefix = sys.argv[1:3]
forbidden_exts = (".key", ".pk8", ".p12", ".pfx", ".agekey")
# Build PEM private key header regex dynamically to avoid literal marker strings in source.
priv_marker = ("-" * 5) + "BEGIN " + r"[A-Z0-9 ]*" + "PRIVATE KEY" + ("-" * 5)
priv_re = re.compile(priv_marker.encode("ascii"))

for name in sorted(os.listdir(out_dir)):
    if name.lower().endswith(forbidden_exts):
        raise SystemExit(f"ERROR: forbidden private key file leaked into release output: {name}")

for name in (
    f"{prefix}-uefi-signing.crt",
    f"{prefix}-pcr-policy.json",
    f"{prefix}-installer-x86_64.ipxe",
    f"{prefix}-rootfs.verity.env",
):
    path = os.path.join(out_dir, name)
    data = open(path, "rb").read()
    if priv_re.search(data):
        raise SystemExit(f"ERROR: private key material detected in release asset: {name}")
PY

echo "PASS: built and verified 11 deterministic release image assets for ${TAG} in ${OUT_ABS}"
