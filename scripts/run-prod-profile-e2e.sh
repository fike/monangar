#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Production-profile QEMU/KVM + custom non-snakeoil OVMF Secure Boot + swtpm + real NTS E2E:
# zero dev escape hatches (--allow-ephemeral-state, --allow-unsynced-rtc,
# --allow-software-key-custody), zero PkKek-1-snakeoil.*, strict PID 1 (--require-luks2
# --require-watchdog), active X.509-SVID, and asserts `ibctl doctor --profile prod` 7/7 PASS
# (fike/monangar#45).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_PROD_HOST_PORT:-19843}"
BOOT_TIMEOUT_SECS="${IBITUS_PROD_TIMEOUT:-90}"
MAX_BOOT_SECS="${IBITUS_PROD_MAX_BOOT_SECS:-10.0}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
NTS_NTP_PORT="${IBITUS_PROD_NTS_NTP_PORT:-11123}"
NTS_KE_PORT="${IBITUS_PROD_NTS_KE_PORT:-14460}"

OUT_DIR="${REPO_ROOT}/out/prod-profile-e2e"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
OVMF_DIR="${OUT_DIR}/ovmf-custom"
ROOTFS_DIR="${OUT_DIR}/rootfs"
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_1="${OUT_DIR}/boot1-measure.log"
SERIAL_2="${OUT_DIR}/boot2-prod.log"
SERIAL_NEG="${OUT_DIR}/boot-neg-secboot.log"
HOST_NTP_LOG="${OUT_DIR}/host-ntpd.log"
HOST_NTP_CONF="${OUT_DIR}/host-ntp.toml"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"
LUKS_KEY_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Boots IbitusOS in strict production profile with custom non-snakeoil PK/KEK/db Secure Boot,
local RFC 8915 NTS server, --require-luks2 --require-watchdog --require-nts, active SVID,
asserts ibctl doctor --profile prod returns 7/7 PASS, and verifies untrusted UKI rejection.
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
        --host-port)
            require_arg "$@"
            HOST_PORT="$2"
            shift 2
            ;;
        --timeout)
            require_arg "$@"
            BOOT_TIMEOUT_SECS="$2"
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

if ! [[ "${HOST_PORT}" =~ ^[0-9]+$ ]] || [ "${HOST_PORT}" -lt 1 ] || [ "${HOST_PORT}" -gt 65535 ]; then
    echo "ERROR: --host-port must be 1..=65535, got '${HOST_PORT}'" >&2
    exit 2
fi
if ! [[ "${BOOT_TIMEOUT_SECS}" =~ ^[0-9]+$ ]] || [ "${BOOT_TIMEOUT_SECS}" -lt 1 ]; then
    echo "ERROR: --timeout must be >= 1 integer seconds, got '${BOOT_TIMEOUT_SECS}'" >&2
    exit 2
fi
if ! [[ "${MAX_BOOT_SECS}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! python3 - "${MAX_BOOT_SECS}" <<'PY'
import sys
v = float(sys.argv[1])
raise SystemExit(0 if 0.0 < v <= 30.0 else 1)
PY
then
    echo "ERROR: IBITUS_PROD_MAX_BOOT_SECS must be in (0, 30.0], got '${MAX_BOOT_SECS}'" >&2
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would generate custom non-snakeoil PK/KEK/db OVMF varstore via scripts/enroll-ovmf-vars.sh"
    echo "[dry-run] Would launch local host ntpd-rs RFC 8915 NTS-KE (${NTS_KE_PORT}) + NTPv4 (${NTS_NTP_PORT}) server with local-stratum = 1"
    echo "[dry-run] Would build 7-Cotis rootfs with zero dev flags (--require-nts, --svid-cert, --svid-status-path) and --prod-profile UKI (-- --require-luks2 --require-watchdog)"
    echo "[dry-run] Would seal LUKS2 state via IBTPMv3 PolicyAuthorize, boot strict prod profile, assert ibctl doctor --profile prod 7/7 PASS, and verify negative Secure Boot rejection"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 sfdisk mkfs.ext4 mmd mcopy mdir swtpm swtpm_ioctl cryptsetup sbsign sbverify; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
HOST_NTP_PID=""
stop_swtpm() {
    if [ -S "${TPM_STATE}/tpm-ctrl.sock" ]; then
        swtpm_ioctl --unix "${TPM_STATE}/tpm-ctrl.sock" -s >/dev/null 2>&1 || true
    fi
    if [ -f "${TPM_STATE}/swtpm.pid" ]; then
        local pid
        pid="$(cat "${TPM_STATE}/swtpm.pid" 2>/dev/null || true)"
        if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            for _ in $(seq 1 40); do
                kill -0 "${pid}" 2>/dev/null || break
                sleep 0.05
            done
            kill -9 "${pid}" 2>/dev/null || true
        fi
    fi
}
# shellcheck disable=SC2329
cleanup() {
    set +e
    if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null || true
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    if [ -n "${HOST_NTP_PID}" ] && kill -0 "${HOST_NTP_PID}" 2>/dev/null; then
        kill "${HOST_NTP_PID}" 2>/dev/null || true
        wait "${HOST_NTP_PID}" 2>/dev/null || true
    fi
    stop_swtpm
    if [ -n "${LUKS_KEY_FILE}" ]; then
        rm -f "${LUKS_KEY_FILE}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> Step 1/7: Building kernel, ntpd-rs, static-pie musl daemons, storage-utils, and host tools"
"${SCRIPT_DIR}/build-kernel.sh" --out "${KERNEL_IMG}"
"${SCRIPT_DIR}/build-ntpd-rs.sh" --cache-dir "${CACHE_DIR}" --out-dir "${NTPD_OUT_DIR}"
(
    cd "${IBITUS_OS_DIR}"
    CC_x86_64_unknown_linux_musl=musl-gcc \
        cargo build --release --locked --target x86_64-unknown-linux-musl \
        -p ipisd -p oquenad -p pisasud -p pisand -p arond -p ocad -p maiand
    cargo build --release --locked -p ibctl
    cargo build --release --locked -p ipisd --bin ibitus-cryptsetup
)

MUSL_DIR="${IBITUS_OS_DIR}/target/x86_64-unknown-linux-musl/release"
IBCTL_BIN="${IBITUS_OS_DIR}/target/release/ibctl"
HOST_CRYPTSETUP="${IBITUS_OS_DIR}/target/release/ibitus-cryptsetup"

rm -rf "${OUT_DIR}"
mkdir -p "${PKI_DIR}" "${ROOTFS_DIR}/etc" "${ROOTFS_DIR}/usr/libexec/ibitus" \
    "${ROOTFS_DIR}/usr/sbin" "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/boot/efi" "${ROOTFS_DIR}/var/lib/ibitus" \
    "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/run" "${ROOTFS_DIR}/tmp" \
    "${OUT_DIR}/state-seed-input/oquenad" "${OUT_DIR}/host-ntp-state" "${TPM_STATE}"
chmod 700 "${PKI_DIR}"

echo "==> Step 2/7: Enrolling custom non-snakeoil PK/KEK/db Secure Boot keys and generating PKI"
"${SCRIPT_DIR}/enroll-ovmf-vars.sh" --out-dir "${OVMF_DIR}"
UEFI_SB_KEY="${OVMF_DIR}/db.key"
UEFI_SB_CERT="${OVMF_DIR}/db.crt"
OVMF_VARS_CUSTOM="${OVMF_DIR}/OVMF_VARS_4M.custom.fd"

cat > "${PKI_DIR}/server.ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,IP:127.0.0.1,URI:spiffe://ibitus.internal/system/oquenad
EOF
cat > "${PKI_DIR}/operator.ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectAltName = URI:spiffe://ibitus.internal/role/operator/prod-e2e
EOF
cat > "${PKI_DIR}/nts.ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:nts.ibitus.internal,IP:10.0.2.2,IP:127.0.0.1
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS Prod-Profile E2E Root CA" -out "${PKI_DIR}/ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
for name in server operator; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/${name}.key" 2>/dev/null
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "/CN=${name}.ibitus.internal" -out "${PKI_DIR}/${name}.csr"
    openssl x509 -req -sha256 -days 7 -in "${PKI_DIR}/${name}.csr" \
        -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
        -extfile "${PKI_DIR}/${name}.ext" -out "${PKI_DIR}/${name}.pem" 2>/dev/null
done
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/nts-ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/nts-ca.key" \
    -subj "/CN=IbitusOS Prod-Profile NTS CA" -out "${PKI_DIR}/nts-ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/nts-server.key" 2>/dev/null
openssl req -new -key "${PKI_DIR}/nts-server.key" -subj "/CN=nts.ibitus.internal" -out "${PKI_DIR}/nts-server.csr"
openssl x509 -req -sha256 -days 7 -in "${PKI_DIR}/nts-server.csr" \
    -CA "${PKI_DIR}/nts-ca.pem" -CAkey "${PKI_DIR}/nts-ca.key" -CAcreateserial \
    -extfile "${PKI_DIR}/nts.ext" -out "${PKI_DIR}/nts-server.pem" 2>/dev/null
cat "${PKI_DIR}/nts-server.pem" "${PKI_DIR}/nts-ca.pem" > "${PKI_DIR}/nts-server.chain.pem"
chmod 600 "${PKI_DIR}/nts-server.key"

openssl ecparam -name prime256v1 -genkey -noout | \
    openssl pkcs8 -topk8 -nocrypt -outform DER -out "${PKI_DIR}/pcr-policy.pk8.der"
chmod 600 "${PKI_DIR}/pcr-policy.pk8.der"

echo "==> Step 3/7: Launching local host ntpd-rs RFC 8915 NTS-KE (${NTS_KE_PORT}) + NTPv4 (${NTS_NTP_PORT}) server"
cat > "${HOST_NTP_CONF}" <<EOF
# SPDX-License-Identifier: Apache-2.0
[observability]
log-level = "info"
observation-path = "${OUT_DIR}/host-ntp-state/observe"
observation-permissions = 0o600

[synchronization]
local-stratum = 1

[[server]]
listen = "127.0.0.1:${NTS_NTP_PORT}"
require-nts = "deny"

[[nts-ke-server]]
listen = "127.0.0.1:${NTS_KE_PORT}"
ntp-server = "10.0.2.2"
ntp-port = ${NTS_NTP_PORT}
certificate-chain-path = "${PKI_DIR}/nts-server.chain.pem"
private-key-path = "${PKI_DIR}/nts-server.key"
EOF
"${NTPD_OUT_DIR}/ntp-daemon" -c "${HOST_NTP_CONF}" >"${HOST_NTP_LOG}" 2>&1 &
HOST_NTP_PID=$!
sleep 0.5
if ! kill -0 "${HOST_NTP_PID}" 2>/dev/null; then
    echo "ERROR: host ntpd-rs NTS server failed to start:" >&2
    cat "${HOST_NTP_LOG}" >&2 || true
    exit 1
fi

echo "==> Step 4/7: Staging strict production 7-Cotis rootfs (zero dev flags)"
for bin in ipisd oquenad pisasud pisand arond ocad ibitus-cotis-probe maiand; do
    install -m 0755 "${MUSL_DIR}/${bin}" "${ROOTFS_DIR}/usr/libexec/ibitus/${bin}"
done
install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-daemon"
install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-ctl"
"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "${STORAGE_UTILS_DIR}"
install -m 0755 "${MUSL_DIR}/ibitus-cryptsetup" "${ROOTFS_DIR}/usr/sbin/cryptsetup"
for util in ibitus-dm-crypt losetup veritysetup blkdiscard; do
    install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${ROOTFS_DIR}/usr/sbin/${util}"
done

install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
install -m 0644 "${PKI_DIR}/nts-ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/nts-ca.pem"
chmod 0700 "${OUT_DIR}/state-seed-input/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${OUT_DIR}/state-seed-input/oquenad/server.key"

printf '127.0.0.1 localhost\n10.0.2.2 nts.ibitus.internal\n' > "${ROOTFS_DIR}/etc/hosts"
chmod 0644 "${ROOTFS_DIR}/etc/hosts"

cat > "${ROOTFS_DIR}/usr/lib/ibitus/ntp.toml" <<EOF
# SPDX-License-Identifier: Apache-2.0
[observability]
log-level = "info"
observation-path = "/run/ibitus/ntp-daemon/observe"
observation-permissions = 0o660

[source-defaults]
poll-interval-limits = { min = 0, max = 2 }
initial-poll-interval = 0

[synchronization]
minimum-agreeing-sources = 1

[[source]]
mode = "nts"
address = "nts.ibitus.internal:${NTS_KE_PORT}"
certificate-authority = "/usr/lib/ibitus/certs/nts-ca.pem"
EOF
cat > "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" <<'EOF'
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
    "--ca-cert", "/usr/lib/ibitus/certs/ca.pem",
    "--svid-cert", "/usr/lib/ibitus/certs/server.pem",
    "--svid-status-path", "/run/ibitus/arond/svid-status.json",
    "--state-dir", "/var/lib/ibitus",
    "--trust-domain", "ibitus.internal",
    "--node-id", "ibitus-prod-vm",
    "--gateway-peer-uid", "1001",
    "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl",
    "--ntp-config", "/usr/lib/ibitus/ntp.toml",
    "--ntp-poll-interval-secs", "2",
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
args = ["--uds", "/run/ibitus/pisasud/pisasud.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--os-version", "0.3.0", "--verity-root-hash", "auto", "--power-request-path", "/run/ibitus/power-pisasud/power.request", "--esp-linux-dir", "/boot/efi/EFI/Linux"]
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
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--server-cert", "/usr/lib/ibitus/certs/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--node-id", "ibitus-prod-vm", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--reset-request-path", "/run/ibitus/power/reset.request", "--luks-device", "/dev/vda6", "--require-pq", "true", "--allow-host-reboot"]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1001
gid = 1001
supplementary_gids = [1000, 1010]
capabilities = []
after = ["arond", "pisand", "pisasud", "ocad", "maiand"]
EOF
chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/ntp.toml" "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml"
chmod -R go-w "${ROOTFS_DIR}"

"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"
EXTRA_CMD="console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-prod:eth0:off"

# Build measurement disk (no --prod-profile) and prod-profile UKI (-- --require-luks2 --require-watchdog).
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${OUT_DIR}/state-seed-input" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "${EXTRA_CMD}" \
    --out-dir "${OUT_DIR}"

"${SCRIPT_DIR}/build-uki-disk.sh" \
    --prod-profile \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "${EXTRA_CMD}" \
    --out-dir "${OUT_DIR}/prod-uki"

"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id prod-pcr-1 \
    --uki "slot-a=${OUT_DIR}/prod-uki/ibitus-slot-a.efi" \
    --out "${OUT_DIR}/pcr-policy-prod.json"

ENDPOINT="https://127.0.0.1:${HOST_PORT}"
run_ibctl_op() {
    "${IBCTL_BIN}" \
        --endpoint "${ENDPOINT}" \
        --server-name localhost \
        --ca-cert "${PKI_DIR}/ca.pem" \
        --client-cert "${PKI_DIR}/operator.pem" \
        --client-key "${PKI_DIR}/operator.key" \
        "$@"
}

wait_for_api() {
    local deadline
    deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
    while true; do
        if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly. Serial log:" >&2
            cat "$1" >&2 || true
            exit 1
        fi
        if run_ibctl_op --timeout-secs 1 --output json node info 2>/dev/null; then
            return 0
        fi
        if ibitus_before_deadline "${deadline}"; then
            sleep 0.2
        else
            echo "ERROR: timed out waiting for oquenad API. Serial log:" >&2
            cat "$1" >&2 || true
            exit 1
        fi
    done
}

echo "==> Step 5/7: Boot 1 (custom Secure Boot) — measuring live PCRs 7 & 12"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --reset-vars \
    --watchdog \
    --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_1}" 2>&1 &
QEMU_PID=$!
wait_for_api "${SERIAL_1}" >/dev/null
quote_json="$(run_ibctl_op --output json aron quote)"
read -r PCR7 PCR12_MEAS < <(python3 -c '
import json, sys
pv = json.loads(sys.argv[1])["pcr_values"]
print(pv["7"], pv["12"])
' "${quote_json}")
kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

# Signed UKI .cmdline is covered by PCR 11 (authorized via pcr-policy-prod.json); PCR 12 measures external overrides (all-zero when none).
PCR12_PROD="${PCR12_MEAS}"
echo "  PCR7=${PCR7:0:12}.. PCR12(meas)=${PCR12_MEAS:0:12}.. PCR12(prod)=${PCR12_PROD:0:12}.."

echo "==> Step 6/7: Sealing LUKS2 state to prod PCR policy, installing --prod-profile UKI, booting Boot 2"
LUKS_KEY_FILE="$(mktemp)"
chmod 600 "${LUKS_KEY_FILE}"
openssl rand -out "${LUKS_KEY_FILE}" 32
SEALED_BLOB="${OUT_DIR}/state-luks.sealed"

rm -f "${TPM_STATE}/tpm-data.sock" "${TPM_STATE}/tpm-ctrl.sock" "${TPM_STATE}/swtpm.pid"
swtpm socket --tpm2 \
    --tpmstate "dir=${TPM_STATE}" \
    --server "type=unixio,path=${TPM_STATE}/tpm-data.sock" \
    --ctrl "type=unixio,path=${TPM_STATE}/tpm-ctrl.sock" \
    --pid "file=${TPM_STATE}/swtpm.pid" \
    --flags not-need-init,startup-clear \
    --daemon
for _ in $(seq 1 100); do
    [ -S "${TPM_STATE}/tpm-data.sock" ] && [ -S "${TPM_STATE}/tpm-ctrl.sock" ] && break
    sleep 0.05
done
swtpm_ioctl --unix "${TPM_STATE}/tpm-ctrl.sock" -i >/dev/null
"${HOST_CRYPTSETUP}" seal-tpm2 \
    --swtpm-sock "${TPM_STATE}/tpm-data.sock" \
    --pcr-policy "${OUT_DIR}/pcr-policy-prod.json" \
    --pcr "7=${PCR7}" \
    --pcr "12=${PCR12_PROD}" \
    --key-file "${LUKS_KEY_FILE}" \
    --out "${SEALED_BLOB}"
stop_swtpm

read -r ESP_START ESP_SECTORS STATE_START STATE_SECTORS < <(
    sfdisk --json "${DISK_IMG}" | python3 -c '
import json, sys
data = json.load(sys.stdin)
parts = {p["name"]: p for p in data["partitiontable"]["partitions"] if "name" in p}
print(parts["ESP"]["start"], parts["ESP"]["size"], parts["state"]["start"], parts["state"]["size"])
'
)
ESP_IMG="${OUT_DIR}/esp-patched.fat"
dd if="${DISK_IMG}" of="${ESP_IMG}" bs=512 skip="${ESP_START}" count="${ESP_SECTORS}" status=none
mmd -i "${ESP_IMG}" ::/EFI/ibitus
mcopy -o -i "${ESP_IMG}" "${SEALED_BLOB}" ::/EFI/ibitus/state-luks.sealed
mcopy -o -i "${ESP_IMG}" "${OUT_DIR}/pcr-policy-prod.json" ::/EFI/ibitus/pcr-policy.json
mcopy -o -i "${ESP_IMG}" "${OUT_DIR}/prod-uki/ibitus-slot-a.efi" ::/EFI/Linux/ibitus-slot-a.efi
dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${ESP_IMG}"

STATE_BYTES=$((STATE_SECTORS * 512))
LUKS_IMG="${OUT_DIR}/state.luks2"
EXT4_IMG="${OUT_DIR}/state.ext4"
truncate -s "${STATE_BYTES}" "${LUKS_IMG}"
/usr/sbin/cryptsetup luksFormat \
    --type luks2 --batch-mode --cipher aes-xts-plain64 --key-size 512 \
    --hash sha256 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
    --uuid "66666666-7777-4888-8999-aaaaaaaaaaaa" --label ibitus-state \
    --key-file "${LUKS_KEY_FILE}" "${LUKS_IMG}" >/dev/null
DATA_OFFSET_BYTES="$(python3 - "${LUKS_IMG}" <<'PY'
import json, struct, sys
with open(sys.argv[1], "rb") as fh:
    hdr_size = struct.unpack(">Q", fh.read(4096)[8:16])[0]
    doc = json.loads(fh.read(hdr_size - 4096).split(b"\x00", 1)[0])
print(int(doc["segments"]["0"]["offset"]))
PY
)"
truncate -s $((STATE_BYTES - DATA_OFFSET_BYTES)) "${EXT4_IMG}"
mkfs.ext4 -q -F -L ibitus-state -d "${OUT_DIR}/state-seed-input" "${EXT4_IMG}" >/dev/null
"${HOST_CRYPTSETUP}" encrypt-payload --key-file "${LUKS_KEY_FILE}" --input "${EXT4_IMG}" --output "${LUKS_IMG}"
ibitus_write_sparse_partition "${LUKS_IMG}" "${DISK_IMG}" "${STATE_START}"
rm -f "${EXT4_IMG}" "${LUKS_IMG}"

t0="$(ibitus_monotonic_now)"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --watchdog \
    --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_2}" 2>&1 &
QEMU_PID=$!
node_info_json="$(wait_for_api "${SERIAL_2}")"
t_boot="$(ibitus_monotonic_elapsed "${t0}")"

# Wait for 7/7 System Cotes and live NTS-authenticated clock sync.
clock_ok=0
for _ in $(seq 1 120); do
    cjson="$(run_ibctl_op --output json aron clock 2>/dev/null || true)"
    if python3 - "${cjson}" <<'PY' 2>/dev/null
import json, sys
c = json.loads(sys.argv[1])
assert c["synchronized"] is True and c["nts_verified"] is True and c["rtc_synced"] is True
PY
    then
        clock_ok=1
        break
    fi
    sleep 0.5
done
if [ "${clock_ok}" -ne 1 ]; then
    echo "ERROR: timed out waiting for real NTS-verified clock sync! Last clock / host ntpd log:" >&2
    run_ibctl_op --output json aron clock >&2 || true
    cat "${HOST_NTP_LOG}" >&2 || true
    cat "${SERIAL_2}" >&2 || true
    exit 1
fi

run_ibctl_op --output json pisasu confirm-boot --notes "prod-profile-e2e" >/dev/null
doctor_json="$(run_ibctl_op --output json doctor --profile prod)"
health_json="$(run_ibctl_op --output json node health)"

python3 - "${t_boot}" "${node_info_json}" "${health_json}" "${doctor_json}" "${MAX_BOOT_SECS}" <<'PY'
import json, sys

t_boot = float(sys.argv[1])
info = json.loads(sys.argv[2])
health = json.loads(sys.argv[3])
doc = json.loads(sys.argv[4])
max_boot = float(sys.argv[5])

assert t_boot < max_boot, f"prod boot >= {max_boot:g}s: {t_boot:.3f}s"
assert info["secure_boot_enabled"] is True, info
assert info["tpm_ready"] is True, info
rss = health["ipisd_rss_bytes"]
assert 0 < rss < 8 * 1024 * 1024, f"ipisd RSS >= 8 MiB: {rss}"
assert doc["healthy"] is True, doc
assert doc["passed_checks"] == 7 and doc["total_checks"] == 7, doc
for c in doc["checks"]:
    assert c["status"] == "PASS", f"check {c['name']} was {c['status']} (expected PASS): {c}"

print(
    f"PASS [prod-profile 7/7]: boot={t_boot:.3f}s (<{max_boot:g}s), ipisd_rss={rss / (1024 * 1024):.2f} MiB (<8 MiB), "
    f"secure_boot=custom-non-snakeoil, ibctl_doctor=7/7 PASS (0 WAIVED)"
)
PY

# Verify deferred watchdog ordering (matches fike/ibitus-os#215):
# LUKS2 state mount finishes first, watchdog arms before System Cotes start.
luks_line="$(grep -n "ipisd: state partition mounted (luks2+ext4)" "${SERIAL_2}" | head -n 1 | cut -d: -f1)"
wdt_line="$(grep -n "ipisd: watchdog active" "${SERIAL_2}" | head -n 1 | cut -d: -f1)"
cotes_line="$(grep -nE "ipisd: started [0-9]+ System Cotes" "${SERIAL_2}" | head -n 1 | cut -d: -f1)"
if [ -z "${luks_line}" ] || [ -z "${wdt_line}" ] || [ -z "${cotes_line}" ] || \
   [ "${luks_line}" -ge "${wdt_line}" ] || [ "${wdt_line}" -ge "${cotes_line}" ]; then
    echo "ERROR: watchdog ordering violation (luks2=${luks_line:-none}, watchdog=${wdt_line:-none}, cotes=${cotes_line:-none})" >&2
    exit 1
fi
if grep -qE "allow-ephemeral-state|allow-unsynced-rtc|allow-software-key-custody|Kernel panic" "${SERIAL_2}"; then
    echo "ERROR: forbidden dev flag warning or Kernel panic in prod serial log!" >&2
    cat "${SERIAL_2}" >&2
    exit 1
fi

kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

echo "==> Step 7/7: Negative Secure Boot check (UKI signed by untrusted key must be rejected by custom OVMF)"
UNTRUSTED_KEY="${OUT_DIR}/untrusted-db.key"
UNTRUSTED_CRT="${OUT_DIR}/untrusted-db.crt"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${UNTRUSTED_KEY}" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${UNTRUSTED_KEY}" -subj "/CN=Untrusted Signer" -out "${UNTRUSTED_CRT}" 2>/dev/null
BAD_DISK="${OUT_DIR}/ibitus-disk-untrusted.img"
cp --sparse=always "${DISK_IMG}" "${BAD_DISK}"
BAD_UKI="${OUT_DIR}/untrusted-slot-a.efi"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --prod-profile \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UNTRUSTED_KEY}" \
    --uefi-cert "${UNTRUSTED_CRT}" \
    --extra-cmdline "${EXTRA_CMD}" \
    --out-dir "${OUT_DIR}/untrusted-uki" >/dev/null
cp -f "${OUT_DIR}/untrusted-uki/ibitus-slot-a.efi" "${BAD_UKI}"
BAD_ESP="${OUT_DIR}/bad-esp.fat"
dd if="${BAD_DISK}" of="${BAD_ESP}" bs=512 skip="${ESP_START}" count="${ESP_SECTORS}" status=none
mcopy -o -i "${BAD_ESP}" "${BAD_UKI}" ::/EFI/Linux/ibitus-slot-a.efi
dd if="${BAD_ESP}" of="${BAD_DISK}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${BAD_ESP}"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" \
    --disk "${BAD_DISK}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${OUT_DIR}/tmp-swtpm-neg" \
    >"${SERIAL_NEG}" 2>&1 &
QEMU_PID=$!
sleep 6
if kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
fi
QEMU_PID=""
if grep -Fq "oquenad: ready" "${SERIAL_NEG}"; then
    echo "ERROR: untrusted UKI unexpectedly bypassed custom Secure Boot db!" >&2
    cat "${SERIAL_NEG}" >&2
    exit 1
fi
rm -rf "${BAD_DISK}" "${OUT_DIR}/tmp-swtpm-neg"
echo "PASS [negative Secure Boot]: UKI signed with untrusted key rejected by custom PK/KEK/db OVMF!"
echo "PASS: Full strict production-profile QEMU/KVM E2E (ibctl doctor 7/7 PASS) succeeded!"
