#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end live QEMU/KVM + OVMF Secure Boot + swtpm Day-0 Maintenance Mode test:
# boots an unprovisioned node into TPM-EK-attested PQ-TLS 1.3 Maintenance Mode,
# proves wrong cert/EK pins fail closed, pushes initial NodeConfig via `ibctl apply`,
# verifies clean transition into mandatory PQ-mTLS, and confirms persistence across reboot
# (fike/monangar#12 AC 1).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_MAINT_HOST_PORT:-19643}"
BOOT_TIMEOUT_SECS="${IBITUS_MAINT_TIMEOUT:-60}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"

OUT_DIR="${REPO_ROOT}/out/maintenance-e2e"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_1="${OUT_DIR}/boot1-maintenance.log"
SERIAL_2="${OUT_DIR}/boot2-provisioned.log"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"
NODE_CFG="${OUT_DIR}/node-config.toml"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Verifies live Day-0 Maintenance Mode (TPM-EK-attested PQ-TLS 1.3), wrong-pin rejection,
ibctl apply provisioning, clean transition to mandatory PQ-mTLS, and reboot persistence.
EOF
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: $1 requires a non-empty argument" >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --host-port) require_arg "$@"; HOST_PORT="$2"; shift 2 ;;
        --timeout) require_arg "$@"; BOOT_TIMEOUT_SECS="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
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

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would stage unprovisioned 7-Cotis rootfs with oquenad --allow-maintenance-mode (no Day-0 seed, no provisioned.json)"
    echo "[dry-run] Would boot QEMU/KVM Boot 1, read TPM_EK_FINGERPRINT + MAINTENANCE_TLS_CERT_SHA256 from serial console"
    echo "[dry-run] Would reject wrong cert/EK pins, run dry-run + live ibctl apply, verify transition to mandatory PQ-mTLS"
    echo "[dry-run] Would reboot Boot 2 and verify Maintenance Mode is bypassed on provisioned node"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi
for req in cargo musl-gcc openssl python3 sfdisk mkfs.ext4 swtpm; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
SNAKEOIL_TMP_KEY=""
# shellcheck disable=SC2329
cleanup() {
    set +e
    if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null || true
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    if [ -n "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> Step 1/4: Building kernel, ntpd-rs, static-pie daemons, storage-utils, and host ibctl"
"${SCRIPT_DIR}/build-kernel.sh" --out "${KERNEL_IMG}"
"${SCRIPT_DIR}/build-ntpd-rs.sh" --cache-dir "${CACHE_DIR}" --out-dir "${NTPD_OUT_DIR}"
(
    cd "${IBITUS_OS_DIR}"
    CC_x86_64_unknown_linux_musl=musl-gcc \
        cargo build --release --locked --target x86_64-unknown-linux-musl \
        -p ipisd -p oquenad -p pisasud -p pisand -p arond -p ocad -p maiand
    cargo build --release --locked -p ibctl
)

MUSL_DIR="${IBITUS_OS_DIR}/target/x86_64-unknown-linux-musl/release"
IBCTL_BIN="${IBITUS_OS_DIR}/target/release/ibctl"

rm -rf "${OUT_DIR}"
mkdir -p "${PKI_DIR}" "${ROOTFS_DIR}/usr/libexec/ibitus" "${ROOTFS_DIR}/usr/sbin" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" "${ROOTFS_DIR}/boot/efi" \
    "${ROOTFS_DIR}/var/lib/ibitus" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/run" "${ROOTFS_DIR}/tmp" \
    "${OUT_DIR}/state-seed-input/oquenad" "${TPM_STATE}"
chmod 700 "${PKI_DIR}"

echo "==> Step 2/4: Generating PKI and staging unprovisioned zero-shell rootfs"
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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/maint-e2e
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS Maint E2E Root CA" -out "${PKI_DIR}/ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
for name in server operator; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/${name}.key" 2>/dev/null
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "/CN=${name}.ibitus.internal" -out "${PKI_DIR}/${name}.csr"
    openssl x509 -req -sha256 -days 7 -in "${PKI_DIR}/${name}.csr" \
        -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
        -extfile "${PKI_DIR}/${name}.ext" -out "${PKI_DIR}/${name}.pem" 2>/dev/null
done

if [ -n "${IBITUS_UEFI_KEY:-}" ] && [ -n "${IBITUS_UEFI_CERT:-}" ]; then
    UEFI_SB_KEY="${IBITUS_UEFI_KEY}"
    UEFI_SB_CERT="${IBITUS_UEFI_CERT}"
else
    SNAKEOIL_TMP_KEY="$(mktemp)"
    chmod 600 "${SNAKEOIL_TMP_KEY}"
    openssl pkey -in /usr/share/ovmf/PkKek-1-snakeoil.key -passin pass:snakeoil -out "${SNAKEOIL_TMP_KEY}"
    UEFI_SB_KEY="${SNAKEOIL_TMP_KEY}"
    UEFI_SB_CERT="/usr/share/ovmf/PkKek-1-snakeoil.pem"
fi

for bin in ipisd oquenad pisasud pisand arond ocad ibitus-cotis-probe maiand; do
    install -m 0755 "${MUSL_DIR}/${bin}" "${ROOTFS_DIR}/usr/libexec/ibitus/${bin}"
done
install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-daemon"
install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-ctl"
"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "${STORAGE_UTILS_DIR}"
install -m 0755 "${MUSL_DIR}/ibitus-cryptsetup" "${ROOTFS_DIR}/usr/sbin/cryptsetup"
for util in ibitus-dm-crypt losetup veritysetup blkdiscard ibitus-partprobe; do
    install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${ROOTFS_DIR}/usr/sbin/${util}"
done

install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
chmod 0700 "${OUT_DIR}/state-seed-input/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${OUT_DIR}/state-seed-input/oquenad/server.key"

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
address = "127.0.0.1:4460"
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
args = ["--uds", "/run/ibitus/arond/arond.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--tpmrm", "/dev/tpmrm0", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--state-dir", "/var/lib/ibitus", "--trust-domain", "ibitus.internal", "--node-id", "ibitus-maint-vm", "--gateway-peer-uid", "1001", "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl", "--ntp-config", "/usr/lib/ibitus/ntp.toml", "--allow-unsynced-rtc"]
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
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--server-cert", "/usr/lib/ibitus/certs/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--node-id", "ibitus-maint-vm", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--allow-maintenance-mode", "--maintenance-marker", "/run/ibitus/oquenad/maintenance.mode", "--tpm-ek-path", "/run/ibitus/tpm-ek.json", "--require-pq", "true", "--allow-host-reboot"]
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

cat > "${NODE_CFG}" <<'EOF'
schema_version = 1
node_id = "ibitus-maint-vm"
trust_domain = "ibitus.internal"
EOF

"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${OUT_DIR}/state-seed-input" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-maint:eth0:off" \
    --out-dir "${OUT_DIR}"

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

echo "==> Step 3/4: Boot 1 — unprovisioned Maintenance Mode -> pinned ibctl apply -> PQ-mTLS"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --reset-vars \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_1}" 2>&1 &
QEMU_PID=$!

ibitus_wait_for_log_pattern "${SERIAL_1}" "MAINTENANCE_ATTESTATION_FP=sha256:" "$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")" "${QEMU_PID}"
IPISD_EK="$(sed -n 's/.*ipisd: tpm-ek fingerprint=sha256:\([0-9a-f]\{64\}\).*/\1/p' "${SERIAL_1}" | head -n 1)"
BANNER_EK="$(sed -n 's/.*TPM_EK_FINGERPRINT=sha256:\([0-9a-f]\{64\}\).*/\1/p' "${SERIAL_1}" | head -n 1)"
CERT_FP="$(sed -n 's/.*MAINTENANCE_TLS_CERT_SHA256=sha256:\([0-9a-f]\{64\}\).*/\1/p' "${SERIAL_1}" | head -n 1)"
if [ -z "${IPISD_EK}" ] || [ "${IPISD_EK}" != "${BANNER_EK}" ] || [ -z "${CERT_FP}" ]; then
    echo "ERROR: missing or mismatched TPM EK / Maintenance TLS fingerprints in serial log" >&2
    cat "${SERIAL_1}" >&2
    exit 1
fi
echo "  Boot 1 Maintenance Mode ready: ek=sha256:${BANNER_EK:0:12}.. cert=sha256:${CERT_FP:0:12}.."

# Negative pin checks must fail closed.
if "${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost apply --file "${NODE_CFG}" \
    --maintenance-fingerprint "sha256:$(printf '0%.0s' {1..64})" --dry-run >/dev/null 2>&1; then
    echo "ERROR: wrong maintenance cert fingerprint was accepted!" >&2
    exit 1
fi
if "${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost apply --file "${NODE_CFG}" \
    --maintenance-fingerprint "sha256:${CERT_FP}" \
    --tpm-ek-fingerprint "sha256:$(printf 'f%.0s' {1..64})" --dry-run >/dev/null 2>&1; then
    echo "ERROR: wrong TPM EK fingerprint was accepted!" >&2
    exit 1
fi
echo "  wrong cert/EK pins rejected fail-closed!"

# Dry-run succeeds while keeping Maintenance Mode active.
"${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost --output json apply \
    --file "${NODE_CFG}" --dry-run \
    --maintenance-fingerprint "sha256:${CERT_FP}" \
    --tpm-ek-fingerprint "sha256:${BANNER_EK}" >/dev/null

# Live apply provisions node and triggers transition to mandatory PQ-mTLS.
"${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost --output json apply \
    --file "${NODE_CFG}" \
    --maintenance-fingerprint "sha256:${CERT_FP}" \
    --tpm-ek-fingerprint "sha256:${BANNER_EK}" >/dev/null

ibitus_wait_for_log_pattern "${SERIAL_1}" "oquenad: maintenance provisioning complete" "$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")" "${QEMU_PID}"
ibitus_wait_for_log_pattern "${SERIAL_1}" "oquenad: ready" "$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")" "${QEMU_PID}"

# Wait for mandatory PQ-mTLS listener readiness.
deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while ! run_ibctl_op --timeout-secs 1 --output json node info >/dev/null 2>&1; do
    if ! ibitus_before_deadline "${deadline}"; then
        echo "ERROR: timed out waiting for post-transition PQ-mTLS API" >&2
        cat "${SERIAL_1}" >&2
        exit 1
    fi
    sleep 0.2
done

# Post-transition: maintenance-only client MUST now be rejected by mandatory mTLS.
if "${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost apply --file "${NODE_CFG}" \
    --dry-run --maintenance-fingerprint "sha256:${CERT_FP}" --tpm-ek-fingerprint "sha256:${BANNER_EK}" >/dev/null 2>&1; then
    echo "ERROR: maintenance client still accepted after transition to mandatory PQ-mTLS!" >&2
    exit 1
fi
diff_json="$(run_ibctl_op --output json diff --file "${NODE_CFG}")"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert not d.get("drifts"), d' "${diff_json}"
run_ibctl_op --output json aron quote >/dev/null
echo "  Boot 1 transition to mandatory PQ-mTLS + zero-drift diff + aron quote verified!"

run_ibctl_op --output json node shutdown --reason "maint-e2e-boot1" --yes >/dev/null
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""

echo "==> Step 4/4: Boot 2 — confirming provisioned node bypasses Maintenance Mode"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_2}" 2>&1 &
QEMU_PID=$!

ibitus_wait_for_log_pattern "${SERIAL_2}" "oquenad: ready" "$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")" "${QEMU_PID}"
if grep -Fq "IBITUS-OS DAY-0 MAINTENANCE MODE" "${SERIAL_2}"; then
    echo "ERROR: provisioned node re-entered Day-0 Maintenance Mode on Boot 2!" >&2
    cat "${SERIAL_2}" >&2
    exit 1
fi
deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while ! run_ibctl_op --timeout-secs 1 --output json node info >/dev/null 2>&1; do
    if ! ibitus_before_deadline "${deadline}"; then
        echo "ERROR: timed out waiting for Boot 2 PQ-mTLS API" >&2
        cat "${SERIAL_2}" >&2
        exit 1
    fi
    sleep 0.2
done
diff2_json="$(run_ibctl_op --output json diff --file "${NODE_CFG}")"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert not d.get("drifts"), d' "${diff2_json}"
run_ibctl_op --output json node shutdown --reason "maint-e2e-done" --yes >/dev/null
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""

echo "PASS: Full live QEMU/KVM Day-0 Maintenance Mode E2E succeeded!"
