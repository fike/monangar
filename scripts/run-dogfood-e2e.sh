#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end 6-Cotis Dogfood MVP functional verification in QEMU/KVM + OVMF + swtpm:
# builds Linux 6.12 KSPP kernel + static-pie musl binaries for all 7 daemons + probe +
# persistent ext4 state partition + EROFS + dm-verity + signed UKI, verifies all 7 gRPC
# services, Tier 1 Cotis lifecycle, Cedar/policy denials, support bundle extraction, and
# real VM reboot persistence across restarts.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_QEMU_HOST_PORT:-18443}"
BOOT_TIMEOUT_SECS="${IBITUS_DOGFOOD_TIMEOUT:-40}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"

OUT_DIR="${REPO_ROOT}/out/dogfood"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_LOG="${OUT_DIR}/dogfood-serial.log"
BUNDLE_TAR="${OUT_DIR}/dogfood-bundle.tar"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Executes the full real-VM 6-Cotis Dogfood MVP functional and cross-reboot persistence pipeline.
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

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would ensure hardened Linux ${KERNEL_VERSION} kernel via scripts/build-kernel.sh and static musl ntpd-rs via scripts/build-ntpd-rs.sh"
    echo "[dry-run] Would build static-pie musl daemons (ipisd, oquenad, pisasud, pisand, arond, ocad, ibitus-cotis-probe, maiand) + host ibctl"
    echo "[dry-run] Would stage zero-shell EROFS + dm-verity + signed UKI + formatted ext4 GPT partition 6 (state)"
    echo "[dry-run] Would boot QEMU/KVM + OVMF + swtpm on port ${HOST_PORT}, exercise all 7 gRPC services, reboot host via ibctl node reboot, and prove persistent state survives"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 tar; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
SNAKEOIL_TMP_KEY=""
cleanup() {
    set +e
    if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    if [ -f "${TPM_STATE}/swtpm.pid" ]; then
        swtpm_pid="$(cat "${TPM_STATE}/swtpm.pid" 2>/dev/null || true)"
        if [ -n "${swtpm_pid}" ] && kill -0 "${swtpm_pid}" 2>/dev/null; then
            kill "${swtpm_pid}" 2>/dev/null || true
        fi
    fi
    if [ -n "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
}
trap cleanup EXIT

echo "==> Step 1/7: Ensuring hardened Linux ${KERNEL_VERSION} kernel is ready"
"${SCRIPT_DIR}/build-kernel.sh" --out "${KERNEL_IMG}"

echo "==> Step 2/7: Compiling all 7 static-pie musl guest binaries + ibitus-cryptsetup + ibitus-cotis-probe + storage-utils + host ibctl"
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
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"

GUEST_BINS=(
    ipisd
    oquenad
    pisasud
    pisand
    arond
    ocad
    ibitus-cotis-probe
    maiand
)

for bin in "${GUEST_BINS[@]}" ibitus-cryptsetup; do
    bin_path="${MUSL_DIR}/${bin}"
    info_line="$(file -b "${bin_path}")"
    echo "  binary: ${bin} -> ${info_line}"
    if [[ "${info_line}" != *"static"* ]]; then
        echo "ERROR: expected static ELF for ${bin_path}, got: ${info_line}" >&2
        exit 1
    fi
done

echo "==> Step 3/7: Generating ephemeral PQ/ECDSA mTLS PKI and UEFI signing cert"
rm -rf "${PKI_DIR}" "${OUT_DIR}"
mkdir -p "${PKI_DIR}" "${OUT_DIR}"
chmod 700 "${PKI_DIR}"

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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/dogfood
EOF

cat > "${PKI_DIR}/untrusted.ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectAltName = URI:spiffe://ibitus.internal/workload/untrusted
EOF

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS Dogfood Ephemeral Root CA" \
    -out "${PKI_DIR}/ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"

sign_leaf() {
    local name="$1"
    local subj="$2"
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/${name}.key" 2>/dev/null
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "${subj}" -out "${PKI_DIR}/${name}.csr"
    openssl x509 -req -sha256 -days 7 \
        -in "${PKI_DIR}/${name}.csr" \
        -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
        -extfile "${PKI_DIR}/${name}.ext" \
        -out "${PKI_DIR}/${name}.pem" 2>/dev/null
}

sign_leaf "server" "/CN=oquenad.ibitus.internal"
sign_leaf "operator" "/CN=operator-dogfood.ibitus.internal"
sign_leaf "untrusted" "/CN=untrusted-workload.ibitus.internal"

# Ephemeral Ed25519 signers for live pisasud sysext and OTA verification.
openssl genpkey -algorithm ED25519 -out "${PKI_DIR}/sysext-signer.key" 2>/dev/null
chmod 600 "${PKI_DIR}/sysext-signer.key"
openssl genpkey -algorithm ED25519 -out "${PKI_DIR}/ota-signer.key" 2>/dev/null
chmod 600 "${PKI_DIR}/ota-signer.key"
openssl ecparam -name prime256v1 -genkey -noout | \
    openssl pkcs8 -topk8 -nocrypt -outform DER -out "${PKI_DIR}/pcr-policy.pk8.der"
chmod 600 "${PKI_DIR}/pcr-policy.pk8.der"

if [ -n "${IBITUS_UEFI_KEY:-}" ] && [ -n "${IBITUS_UEFI_CERT:-}" ]; then
    UEFI_SB_KEY="${IBITUS_UEFI_KEY}"
    UEFI_SB_CERT="${IBITUS_UEFI_CERT}"
else
    SNAKEOIL_KEY="/usr/share/ovmf/PkKek-1-snakeoil.key"
    SNAKEOIL_CERT="/usr/share/ovmf/PkKek-1-snakeoil.pem"
    if [ ! -f "${SNAKEOIL_KEY}" ] || [ ! -f "${SNAKEOIL_CERT}" ]; then
        echo "ERROR: OVMF snakeoil Secure Boot keypair not found (${SNAKEOIL_KEY}, ${SNAKEOIL_CERT})" >&2
        exit 1
    fi
    echo "[warn] Using OVMF test snakeoil Secure Boot keypair (non-production)" >&2
    SNAKEOIL_TMP_KEY="$(mktemp)"
    chmod 600 "${SNAKEOIL_TMP_KEY}"
    openssl pkey -in "${SNAKEOIL_KEY}" -passin pass:snakeoil -out "${SNAKEOIL_TMP_KEY}"
    UEFI_SB_KEY="${SNAKEOIL_TMP_KEY}"
    UEFI_SB_CERT="${SNAKEOIL_CERT}"
fi

echo "==> Step 4/7: Staging zero-shell 6-Cotis rootfs and formatting ext4 state disk"
rm -rf "${ROOTFS_DIR}" "${OUT_DIR}/state-seed-input"
mkdir -p \
    "${ROOTFS_DIR}/usr/libexec/ibitus" \
    "${ROOTFS_DIR}/usr/sbin" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/boot/efi" \
    "${ROOTFS_DIR}/var/lib/ibitus" \
    "${ROOTFS_DIR}/proc" \
    "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/run" \
    "${ROOTFS_DIR}/tmp" \
    "${OUT_DIR}/state-seed-input/oquenad" \
    "${OUT_DIR}/state-seed-input/images" \
    "${OUT_DIR}/state-seed-input/ota"

for bin in "${GUEST_BINS[@]}"; do
    install -m 0755 "${MUSL_DIR}/${bin}" "${ROOTFS_DIR}/usr/libexec/ibitus/${bin}"
done

"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "${STORAGE_UTILS_DIR}"
install -m 0755 "${MUSL_DIR}/ibitus-cryptsetup" "${ROOTFS_DIR}/usr/sbin/cryptsetup"
for util in ibitus-dm-crypt losetup veritysetup blkdiscard; do
    install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${ROOTFS_DIR}/usr/sbin/${util}"
done

"${SCRIPT_DIR}/build-ntpd-rs.sh" --cache-dir "${CACHE_DIR}" --out-dir "${NTPD_OUT_DIR}"
install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-daemon"
install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-ctl"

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
chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/ntp.toml"

install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
python3 - "${PKI_DIR}/sysext-signer.key" "${ROOTFS_DIR}/usr/lib/ibitus/certs/sysext-signers.json" "dogfood-sysext-1" <<'PY'
import base64, json, subprocess, sys
key_path, out_path, key_id = sys.argv[1:4]
der = subprocess.check_output(["openssl", "pkey", "-in", key_path, "-pubout", "-outform", "DER"])
raw = der[-32:]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"signers": {key_id: base64.b64encode(raw).decode("ascii")}}, fh)
PY
python3 - "${PKI_DIR}/ota-signer.key" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ota-signers.json" "dogfood-ota-1" <<'PY'
import base64, json, subprocess, sys
key_path, out_path, key_id = sys.argv[1:4]
der = subprocess.check_output(["openssl", "pkey", "-in", key_path, "-pubout", "-outform", "DER"])
raw = der[-32:]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"signers": {key_id: base64.b64encode(raw).decode("ascii")}}, fh)
PY
chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/certs/sysext-signers.json" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ota-signers.json"

# Build signed immutable EROFS + dm-verity sysext seeded into /var/lib/ibitus/images.
rm -rf "${OUT_DIR}/sysext-src" "${OUT_DIR}/sysext-out"
mkdir -p "${OUT_DIR}/sysext-src/usr/lib/ibitus/ext"
printf 'dogfood-sysext-verified-payload\n' > "${OUT_DIR}/sysext-src/usr/lib/ibitus/ext/marker.txt"
chmod 0644 "${OUT_DIR}/sysext-src/usr/lib/ibitus/ext/marker.txt"
"${SCRIPT_DIR}/build-sysext.sh" \
    --name dogfood-ext \
    --version 0.3.0 \
    --src-dir "${OUT_DIR}/sysext-src" \
    --out-dir "${OUT_DIR}/sysext-out" \
    --signing-key "${PKI_DIR}/sysext-signer.key" \
    --key-id dogfood-sysext-1
install -m 0644 "${OUT_DIR}/sysext-out/dogfood-ext.erofs" "${OUT_DIR}/state-seed-input/images/dogfood-ext.erofs"
install -m 0644 "${OUT_DIR}/sysext-out/dogfood-ext.verity" "${OUT_DIR}/state-seed-input/images/dogfood-ext.erofs.verity"
install -m 0644 "${OUT_DIR}/sysext-out/dogfood-ext.sig" "${OUT_DIR}/state-seed-input/images/dogfood-ext.sig"
SYSEXT_ROOT_HASH="$(tr -d '[:space:]' < "${OUT_DIR}/sysext-out/dogfood-ext.roothash")"

# Private keys never enter immutable EROFS; seed exclusively onto ext4 state partition.
chmod 0700 "${OUT_DIR}/state-seed-input/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${OUT_DIR}/state-seed-input/oquenad/server.key"

cat > "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

[[cotes]]
name = "pisand"
exec_path = "/usr/libexec/ibitus/pisand"
args = [
    "--uds", "/run/ibitus/pisand/pisand.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--state-dir", "/var/lib/ibitus",
]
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
# Offline Dogfood VM keeps --allow-unsynced-rtc (no external NTS server) while
# exercising the real ntp-daemon + ntp-ctl producer path and TPM 2.0 PCR sealing.
args = [
    "--uds", "/run/ibitus/arond/arond.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--tpmrm", "/dev/tpmrm0",
    "--ca-cert", "/usr/lib/ibitus/certs/ca.pem",
    "--state-dir", "/var/lib/ibitus",
    "--trust-domain", "ibitus.internal",
    "--node-id", "ibitus-dogfood-vm",
    "--gateway-peer-uid", "1001",
    "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl",
    "--ntp-config", "/usr/lib/ibitus/ntp.toml",
    "--allow-unsynced-rtc",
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
args = [
    "--uds", "/run/ibitus/pisasud/pisasud.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--state-dir", "/var/lib/ibitus",
    "--os-version", "0.2.0",
    "--verity-root-hash", "auto",
    "--power-request-path", "/run/ibitus/power-pisasud/power.request",
    "--sysext-trust-anchors", "/usr/lib/ibitus/certs/sysext-signers.json",
    "--sysext-root", "/var/lib/ibitus/images",
    "--ota-trust-anchors", "/usr/lib/ibitus/certs/ota-signers.json",
    "--ota-file-root", "/var/lib/ibitus/ota",
    "--esp-linux-dir", "/boot/efi/EFI/Linux",
]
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
args = [
    "--uds", "/run/ibitus/ocad/ocad.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--state-dir", "/var/lib/ibitus",
    "--cgroup-root", "/sys/fs/cgroup",
    "--audit-log", "/run/ibitus/audit/events.jsonl",
]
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
args = [
    "--uds", "/run/ibitus/maiand/maiand.sock",
    "--socket-mode", "0660",
    "--allowed-peer-uid", "1001",
    "--allowed-peer-cgroup", "/system/oquenad",
    "--audit-log", "/run/ibitus/audit/events.jsonl",
    "--kmsg-path", "/dev/kmsg",
]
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
args = [
    "--listen", "0.0.0.0:7443",
    "--uds", "/run/ibitus/oquenad/oquenad.sock",
    "--socket-mode", "0660",
    "--ca-cert", "/usr/lib/ibitus/certs/ca.pem",
    "--server-cert", "/usr/lib/ibitus/certs/server.pem",
    "--server-key", "/var/lib/ibitus/oquenad/server.key",
    "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl",
    "--node-id", "ibitus-dogfood-vm",
    "--trust-domain", "ibitus.internal",
    "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock",
    "--pisand-uds", "/run/ibitus/pisand/pisand.sock",
    "--arond-uds", "/run/ibitus/arond/arond.sock",
    "--ocad-uds", "/run/ibitus/ocad/ocad.sock",
    "--maiand-uds", "/run/ibitus/maiand/maiand.sock",
    "--audit-log", "/run/ibitus/audit/events.jsonl",
    "--power-request-path", "/run/ibitus/power/power.request",
    "--reset-request-path", "/run/ibitus/power/reset.request",
    "--require-pq", "true",
    "--allow-host-reboot",
]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1001
gid = 1001
supplementary_gids = [1000, 1010]
capabilities = []
after = ["arond", "pisand", "pisasud", "ocad", "maiand"]
EOF

chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml"
chmod -R go-w "${ROOTFS_DIR}"

"${MUSL_DIR}/ipisd" --manifest "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" --dry-run

"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"

# Pass 1: produce deterministic Slot B UKI artifact so it can be seeded as a signed OTA payload.
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-poc1:eth0:off" \
    --out-dir "${OUT_DIR}/ota-prep"

EXPECTED_ROOT_HASH="$(tr -d '[:space:]' < "${OUT_DIR}/ibitus-rootfs.roothash")"
install -m 0644 "${OUT_DIR}/ibitus-rootfs.erofs" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.erofs"
install -m 0644 "${OUT_DIR}/ibitus-rootfs.verity" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.verity"
install -m 0644 "${OUT_DIR}/ota-prep/ibitus-slot-b.efi" "${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi"

"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id dogfood-pcr-1 \
    --uki "slot-a=${OUT_DIR}/ota-prep/ibitus-slot-a.efi" \
    --out "${OUT_DIR}/pcr-policy-slot-a.json"
"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id dogfood-pcr-1 \
    --uki "slot-b=${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi" \
    --out "${OUT_DIR}/pcr-policy-slot-b.json" \
    --entry-out "${OUT_DIR}/pcr-policy-entry-b.json"

python3 - "${PKI_DIR}/ota-signer.key" "dogfood-ota-1" "${EXPECTED_ROOT_HASH}" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.erofs" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.verity" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi" \
    "${OUT_DIR}/pcr-policy-entry-b.json" \
    "${OUT_DIR}/state-seed-input/ota/manifest.json" <<'PY'
import base64, hashlib, json, subprocess, sys, tempfile, time

key_path, key_id, root_hash, erofs_p, verity_p, uki_p, pcr_entry_p, out_p = sys.argv[1:9]

def sha256_file(p: str) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

with open(pcr_entry_p, "r", encoding="utf-8") as ef:
    pcr_entry = json.load(ef)

manifest = {
    "schema_version": 1,
    "target_version": "0.3.0-dogfood",
    "security_epoch": 2,
    "expires_unix_ms": int(time.time() * 1000) + 7 * 86400 * 1000,
    "rootfs_sha256": sha256_file(erofs_p),
    "verity_sha256": sha256_file(verity_p),
    "uki_sha256": sha256_file(uki_p),
    "verity_root_hash": root_hash.lower(),
    "rootfs_uri": "file:///var/lib/ibitus/ota/ibitus-rootfs.erofs",
    "verity_uri": "file:///var/lib/ibitus/ota/ibitus-rootfs.verity",
    "uki_uri": "file:///var/lib/ibitus/ota/ibitus-slot-b.efi",
    "pcr_policy_entry": pcr_entry,
}
payload = b"ibitus-ota-manifest-v1\x00" + json.dumps(manifest, separators=(",", ":")).encode("utf-8")
with tempfile.NamedTemporaryFile(delete=False) as tf_in, tempfile.NamedTemporaryFile(delete=False) as tf_sig:
    tf_in.write(payload)
    in_name, sig_name = tf_in.name, tf_sig.name
try:
    subprocess.check_call([
        "openssl", "pkeyutl", "-sign", "-rawin",
        "-inkey", key_path, "-in", in_name, "-out", sig_name,
    ])
    with open(sig_name, "rb") as sf:
        sig_b64 = base64.b64encode(sf.read()).decode("ascii")
finally:
    import os
    for fn in (in_name, sig_name):
        if os.path.exists(fn):
            os.remove(fn)

envelope = {
    "key_id": key_id,
    "signature_b64": sig_b64,
    "manifest": manifest,
}
with open(out_p, "w", encoding="utf-8") as fh:
    json.dump(envelope, fh)
PY
chmod 0644 "${OUT_DIR}/state-seed-input/ota/manifest.json"

"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${OUT_DIR}/state-seed-input" \
    --pcr-policy "${OUT_DIR}/pcr-policy-slot-a.json" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-poc1:eth0:off" \
    --out-dir "${OUT_DIR}"

if ! cmp -s "${OUT_DIR}/ota-prep/ibitus-slot-a.efi" "${OUT_DIR}/ibitus-slot-a.efi"; then
    echo "ERROR: Pass 2 ibitus-slot-a.efi differs from Pass 1 signed PCR policy target!" >&2
    exit 1
fi

echo "==> Step 5/7: Booting 6-Cotis IbitusOS in QEMU/KVM + OVMF Secure Boot + swtpm"
rm -rf "${TPM_STATE}" "${SERIAL_LOG}"
t0="$(ibitus_monotonic_now)"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --allow-reboot \
    --reset-vars \
    --disk "${OUT_DIR}/ibitus-disk.img" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_LOG}" 2>&1 &
QEMU_PID=$!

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
    local deadline info
    deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
    while true; do
        if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly. Serial log:" >&2
            cat "${SERIAL_LOG}" >&2 || true
            exit 1
        fi
        if info="$(run_ibctl_op --timeout-secs 1 --output json node info 2>/dev/null)"; then
            echo "${info}"
            return 0
        fi
        if ibitus_before_deadline "${deadline}"; then
            sleep 0.2
        else
            echo "ERROR: Timed out waiting for oquenad mTLS endpoint. Serial log:" >&2
            cat "${SERIAL_LOG}" >&2 || true
            exit 1
        fi
    done
}

node_info_json="$(wait_for_api)"
t_boot="$(ibitus_monotonic_elapsed "${t0}")"

wait_for_cotes() {
    local rows=""
    for _ in $(seq 1 75); do
        rows="$(run_ibctl_op --output json node system-cotes 2>/dev/null || true)"
        if python3 - "$rows" <<'PY' 2>/dev/null
import json, sys
rows = json.loads(sys.argv[1])
assert len(rows) == 7
assert all(r["running"] and r["pid"] > 1 for r in rows)
PY
        then
            echo "${rows}"
            return 0
        fi
        sleep 0.2
    done
    echo "ERROR: timed out waiting for all 7 System Cotes. Last rows: ${rows}" >&2
    return 1
}

# Allow brief settle for all 7 System Cotes sockets to bind cleanly.
cotes_json="$(wait_for_cotes)"

echo "==> Step 6/7: Exercising all 7 gRPC services, Tier 1 Cotis isolation, negative guards & bundle"
node_health_json="$(run_ibctl_op --output json node health)"
aron_status_json="$(run_ibctl_op --output json aron status)"
aron_clock_json="$(run_ibctl_op --output json aron clock)"
aron_bundle_json="$(run_ibctl_op --output json aron bundle)"
aron_jwt_json="$(run_ibctl_op --output json aron mint-jwt --audience dogfood-check --subject-cotis-id probe-01)"
pisan_ifaces_json="$(run_ibctl_op --output json pisan interfaces)"
pisan_mesh_json="$(run_ibctl_op --output json pisan mesh)"
pisan_stats_json="$(run_ibctl_op --output json pisan stats)"
storage_status_json="$(run_ibctl_op --output json storage status)"
storage_create_json="$(run_ibctl_op --output json storage create-volume --name dogfood-vol --size-bytes 1048576)"
storage_vols_json="$(run_ibctl_op --output json storage volumes)"

# Live non-root pisasud sysext mount -> list -> unmount using static-pie musl losetup/veritysetup.
sysext_mount_json="$(run_ibctl_op --output json pisasu sysext mount \
    --name dogfood-ext \
    --image /var/lib/ibitus/images/dogfood-ext.erofs \
    --verity-hash "${SYSEXT_ROOT_HASH}" \
    --signature "${OUT_DIR}/sysext-out/dogfood-ext.sig")"
sysext_list_json="$(run_ibctl_op --output json pisasu sysext list)"
sysext_unmount_json="$(run_ibctl_op --output json pisasu sysext unmount --name dogfood-ext)"

# Tier 1 isolated workload lifecycle (allocate -> start -> list -> freeze -> thaw -> hotplug -> stop -> free).
cotis_alloc_json="$(run_ibctl_op --output json cotis allocate --id probe-01 --tier oci --trusted --image local://probe --cmd /usr/libexec/ibitus/ibitus-cotis-probe)"
cotis_start_json="$(run_ibctl_op --output json cotis start --id probe-01)"
cotis_list_json="$(run_ibctl_op --output json cotis list)"
cotis_freeze_json="$(run_ibctl_op --output json cotis freeze --id probe-01)"
cotis_thaw_json="$(run_ibctl_op --output json cotis thaw --id probe-01)"
cotis_hotplug_json="$(run_ibctl_op --output json cotis hotplug --id probe-01 --memory-mb 64 --pids-max 32)"
cotis_stop_json="$(run_ibctl_op --output json cotis stop --id probe-01 --grace 1)"
cotis_free_json="$(run_ibctl_op --output json cotis free --id probe-01 --yes)"

# Negative security & guardrail checks.
set +e
untrusted_err="$(
    "${IBCTL_BIN}" \
        --endpoint "${ENDPOINT}" \
        --server-name localhost \
        --ca-cert "${PKI_DIR}/ca.pem" \
        --client-cert "${PKI_DIR}/untrusted.pem" \
        --client-key "${PKI_DIR}/untrusted.key" \
        --output json node info 2>&1
)"
untrusted_rc=$?

untrusted_oci_err="$(run_ibctl_op cotis allocate --id bad-untrusted --tier oci --image local://x --cmd /usr/libexec/ibitus/ibitus-cotis-probe 2>&1)"
untrusted_oci_rc=$?

io_uring_oci_err="$(run_ibctl_op cotis allocate --id bad-uring --tier oci --trusted --io-uring --image local://x --cmd /usr/libexec/ibitus/ibitus-cotis-probe 2>&1)"
io_uring_oci_rc=$?

sys_debug_err="$(run_ibctl_op cotis debug --target oquenad --image local://dbg --ttl 60 2>&1)"
sys_debug_rc=$?
set -e

if [ "${untrusted_rc}" -eq 0 ] || [ "${untrusted_oci_rc}" -eq 0 ] || [ "${io_uring_oci_rc}" -eq 0 ] || [ "${sys_debug_rc}" -eq 0 ]; then
    echo "ERROR: security guardrail check unexpectedly succeeded (rcs: ${untrusted_rc}, ${untrusted_oci_rc}, ${io_uring_oci_rc}, ${sys_debug_rc})" >&2
    exit 1
fi

inspect_procs_json="$(run_ibctl_op --output json inspect processes)"
inspect_cgroup_json="$(run_ibctl_op --output json inspect cgroup --cotis-id oquenad)"
inspect_kmsg_json="$(run_ibctl_op --output json inspect kmsg --tail 15)"
inspect_lsm_json="$(run_ibctl_op --output json inspect lsm)"
bundle_meta_json="$(run_ibctl_op --output json inspect bundle --out "${BUNDLE_TAR}")"

if ! grep -Fq "ibitus-bundle/processes.json" < <(tar -tf "${BUNDLE_TAR}"); then
    echo "ERROR: support bundle missing processes.json entry" >&2
    exit 1
fi
if grep -Fq "PRIVATE KEY" "${BUNDLE_TAR}"; then
    echo "ERROR: support bundle leaked PRIVATE KEY string" >&2
    exit 1
fi

echo "==> Step 7/7: Confirming Slot A, same-slot reboot (TPM unseal), then live Slot B OTA via pisasud --reboot"
confirm_boot_json="$(run_ibctl_op --output json pisasu confirm-boot --notes "dogfood-pre-reboot")"
reboot_resp_json="$(run_ibctl_op --output json node reboot --reason "dogfood-e2e-reboot" --yes)"

# Wait for serial log to show graceful reboot + second PID 1 boot marker (Slot A)!
deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while true; do
    mounts_count="$(grep -c "ipisd: mounts ready" "${SERIAL_LOG}" 2>/dev/null || true)"
    if [ "${mounts_count}" -ge 2 ]; then
        break
    fi
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited instead of rebooting into Boot 2 (Slot A). Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: Timed out waiting for Boot 2 (Slot A) after ibctl node reboot. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done

node_after_reboot_json="$(wait_for_api)"
wait_for_cotes >/dev/null
storage_after_reboot_json=""
for _ in $(seq 1 75); do
    if storage_after_reboot_json="$(run_ibctl_op --output json storage volumes 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
if [ -z "${storage_after_reboot_json}" ]; then
    echo "ERROR: timed out waiting for pisasud.sock / storage volumes after Boot 2 reboot" >&2
    exit 1
fi
pisasu_after_reboot_json="$(run_ibctl_op --output json pisasu status)"
aron_jwt_after_reboot_json="$(run_ibctl_op --output json aron mint-jwt --audience post-reboot --subject-cotis-id probe-01)"
EXPECTED_ROOT_HASH="$(tr -d '[:space:]' < "${OUT_DIR}/ibitus-rootfs.roothash")"

# Stage and commit Slot B OTA via non-root pisasud and trigger graceful reboot into Slot B
# preserving TPM2_PolicyAuthorize (IBTPMv3) custody across PCR 11 transition (#172).
ota_stage_json="$(run_ibctl_op --output json pisasu stage \
    --uri file:///var/lib/ibitus/ota/manifest.json \
    --verity-hash "${EXPECTED_ROOT_HASH}")"
ota_stage_saga="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["staged"] is True, d; print(d["saga_id"])' "${ota_stage_json}")"
ota_commit_json="$(run_ibctl_op --output json pisasu commit --saga-id "${ota_stage_saga}" --reboot --yes)"

# Wait for serial log to show second graceful reboot + third PID 1 boot marker (Slot B)!
deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while true; do
    mounts_count="$(grep -c "ipisd: mounts ready" "${SERIAL_LOG}" 2>/dev/null || true)"
    if [ "${mounts_count}" -ge 3 ]; then
        break
    fi
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited instead of rebooting into Boot 3 (Slot B). Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: Timed out waiting for Boot 3 (Slot B) after pisasud OTA commit --reboot. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done

node_after_ota_json="$(wait_for_api)"
wait_for_cotes >/dev/null
storage_after_ota_json=""
for _ in $(seq 1 75); do
    if storage_after_ota_json="$(run_ibctl_op --output json storage volumes 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
if [ -z "${storage_after_ota_json}" ]; then
    echo "ERROR: timed out waiting for pisasud.sock / storage volumes after Slot B OTA reboot" >&2
    exit 1
fi
pisasu_after_ota_json="$(run_ibctl_op --output json pisasu status)"
aron_jwt_after_ota_json="$(run_ibctl_op --output json aron mint-jwt --audience post-ota-slot-b --subject-cotis-id probe-01)"
confirm_slot_b_json="$(run_ibctl_op --output json pisasu confirm-boot --notes "dogfood-slot-b-healthy")"

export DF_BOOT_SECS="${t_boot}"
export DF_NODE_INFO="${node_info_json}"
export DF_HEALTH="${node_health_json}"
export DF_COTES="${cotes_json}"
export DF_ARON_STATUS="${aron_status_json}"
export DF_ARON_CLOCK="${aron_clock_json}"
export DF_ARON_BUNDLE="${aron_bundle_json}"
export DF_ARON_JWT="${aron_jwt_json}"
export DF_PISAN_IFACES="${pisan_ifaces_json}"
export DF_PISAN_MESH="${pisan_mesh_json}"
export DF_PISAN_STATS="${pisan_stats_json}"
export DF_STORAGE_STATUS="${storage_status_json}"
export DF_STORAGE_CREATE="${storage_create_json}"
export DF_STORAGE_VOLS="${storage_vols_json}"
export DF_SYSEXT_MOUNT="${sysext_mount_json}"
export DF_SYSEXT_LIST="${sysext_list_json}"
export DF_SYSEXT_UNMOUNT="${sysext_unmount_json}"
export DF_OTA_STAGE="${ota_stage_json}"
export DF_OTA_COMMIT="${ota_commit_json}"
export DF_AFTER_OTA_NODE="${node_after_ota_json}"
export DF_AFTER_OTA_VOLS="${storage_after_ota_json}"
export DF_AFTER_OTA_PISASU="${pisasu_after_ota_json}"
export DF_AFTER_OTA_JWT="${aron_jwt_after_ota_json}"
export DF_CONFIRM_B="${confirm_slot_b_json}"
export DF_COTIS_ALLOC="${cotis_alloc_json}"
export DF_COTIS_START="${cotis_start_json}"
export DF_COTIS_LIST="${cotis_list_json}"
export DF_COTIS_FREEZE="${cotis_freeze_json}"
export DF_COTIS_THAW="${cotis_thaw_json}"
export DF_COTIS_HOTPLUG="${cotis_hotplug_json}"
export DF_COTIS_STOP="${cotis_stop_json}"
export DF_COTIS_FREE="${cotis_free_json}"
export DF_INSPECT_PROCS="${inspect_procs_json}"
export DF_INSPECT_CGROUP="${inspect_cgroup_json}"
export DF_INSPECT_KMSG="${inspect_kmsg_json}"
export DF_INSPECT_LSM="${inspect_lsm_json}"
export DF_BUNDLE_META="${bundle_meta_json}"
export DF_CONFIRM="${confirm_boot_json}"
export DF_REBOOT="${reboot_resp_json}"
export DF_AFTER_NODE="${node_after_reboot_json}"
export DF_AFTER_VOLS="${storage_after_reboot_json}"
export DF_AFTER_PISASU="${pisasu_after_reboot_json}"
export DF_AFTER_JWT="${aron_jwt_after_reboot_json}"
export DF_EXPECTED_ROOT_HASH="${EXPECTED_ROOT_HASH}"

python3 - <<'PY'
import json, os

boot_secs = float(os.environ["DF_BOOT_SECS"])
assert boot_secs < 10.0, f"Dogfood boot >= 10s: {boot_secs:.3f}s"

info = json.loads(os.environ["DF_NODE_INFO"])
assert info["node_id"] == "ibitus-dogfood-vm", info
assert info["tpm_ready"] is True, info
assert info["secure_boot_enabled"] is True, info

health = json.loads(os.environ["DF_HEALTH"])
assert health["dm_verity_enforced"] is True, health
assert health["clock_synchronized"] is True, health
rss = health["ipisd_rss_bytes"]
assert 0 < rss < 8 * 1024 * 1024, f"ipisd RSS >= 8 MiB: {rss}"

cotes = json.loads(os.environ["DF_COTES"])
assert len(cotes) == 7, cotes
assert all(c["running"] and c["pid"] > 1 for c in cotes), cotes
assert len({c["pid"] for c in cotes}) == 7, cotes
expected_names = {"arond", "pisasud", "pisand", "ocad", "maiand", "oquenad", "ntp-daemon"}
assert {c["name"] for c in cotes} == expected_names, cotes

aron_s = json.loads(os.environ["DF_ARON_STATUS"])
assert aron_s["tpm_resource_manager_ok"] is True, aron_s
assert json.loads(os.environ["DF_ARON_CLOCK"])["synchronized"] is True
assert json.loads(os.environ["DF_ARON_BUNDLE"])["authorities"] >= 1
jwt = json.loads(os.environ["DF_ARON_JWT"])["token"]
assert jwt.count(".") == 2, jwt

ifaces = json.loads(os.environ["DF_PISAN_IFACES"])
names = {i["name"] for i in ifaces}
assert "lo" in names and "eth0" in names, ifaces
_ = json.loads(os.environ["DF_PISAN_MESH"])
_ = json.loads(os.environ["DF_PISAN_STATS"])

st = json.loads(os.environ["DF_STORAGE_STATUS"])
assert st["filesystem"] == "ext4", st
assert st["total_bytes"] > 0, st
assert json.loads(os.environ["DF_STORAGE_CREATE"])["volume_id"] == "dogfood-vol"
assert any(v["volume_id"] == "dogfood-vol" for v in json.loads(os.environ["DF_STORAGE_VOLS"]))

assert json.loads(os.environ["DF_COTIS_ALLOC"])["state"] == "ALLOCATED"
started = json.loads(os.environ["DF_COTIS_START"])
assert started["state"] == "RUNNING" and started["pid"] > 1, started
assert len(json.loads(os.environ["DF_COTIS_LIST"])) == 1
assert json.loads(os.environ["DF_COTIS_FREEZE"])["state"] == "FROZEN"
assert json.loads(os.environ["DF_COTIS_THAW"])["state"] == "RUNNING"
assert json.loads(os.environ["DF_COTIS_HOTPLUG"])["pids_max"] == 32
assert json.loads(os.environ["DF_COTIS_STOP"])["state"] == "STOPPED"
assert json.loads(os.environ["DF_COTIS_FREE"])["removed"] is True

procs = json.loads(os.environ["DF_INSPECT_PROCS"])
assert len(procs) >= 7, procs
cg = json.loads(os.environ["DF_INSPECT_CGROUP"])
assert cg["memory_current_bytes"] > 0, cg
kmsg = json.loads(os.environ["DF_INSPECT_KMSG"])
assert len(kmsg) > 0, kmsg
lsm = json.loads(os.environ["DF_INSPECT_LSM"])
assert len(lsm) >= 1, f"Expected Cedar/policy denial recorded in maiand LSM log, got: {lsm}"
assert json.loads(os.environ["DF_BUNDLE_META"])["bytes"] >= 1024

assert json.loads(os.environ["DF_CONFIRM"])["confirmed"] is True
assert json.loads(os.environ["DF_REBOOT"])["accepted"] is True
assert json.loads(os.environ["DF_OTA_STAGE"])["staged"] is True
assert json.loads(os.environ["DF_OTA_COMMIT"])["committed"] is True
assert json.loads(os.environ["DF_CONFIRM_B"])["confirmed"] is True

sx_m = json.loads(os.environ["DF_SYSEXT_MOUNT"])
assert sx_m["verified"] is True and sx_m["mounted"] is True, sx_m
sx_l = json.loads(os.environ["DF_SYSEXT_LIST"])
assert any(e["name"] == "dogfood-ext" and e["mounted"] is True and e["verified"] is True for e in sx_l), sx_l
sx_u = json.loads(os.environ["DF_SYSEXT_UNMOUNT"])
assert sx_u["unmounted"] is True, sx_u

expected_hash = os.environ["DF_EXPECTED_ROOT_HASH"].lower()

after_node = json.loads(os.environ["DF_AFTER_NODE"])
assert after_node["node_id"] == "ibitus-dogfood-vm", after_node
assert after_node["secure_boot_enabled"] is True, after_node
after_vols = json.loads(os.environ["DF_AFTER_VOLS"])
assert any(v["volume_id"] == "dogfood-vol" for v in after_vols), after_vols
after_pisasu = json.loads(os.environ["DF_AFTER_PISASU"])
assert after_pisasu.get("active_slot") in ("SLOT_ID_A", "A", "a", 1), f"expected Slot A after same-slot reboot, got: {after_pisasu}"
active_a = [
    s for s in after_pisasu.get("slots", [])
    if s.get("active") is True and s.get("slot") == after_pisasu.get("active_slot")
]
assert len(active_a) == 1, f"expected 1 active Slot A, got: {after_pisasu}"
assert len(expected_hash) == 64 and active_a[0].get("verity_root_hash", "").lower() == expected_hash, (
    f"Slot A verity root hash mismatch: expected={expected_hash}, got={after_pisasu}"
)
after_jwt = json.loads(os.environ["DF_AFTER_JWT"])["token"]
assert after_jwt.count(".") == 2, after_jwt

after_ota_node = json.loads(os.environ["DF_AFTER_OTA_NODE"])
assert after_ota_node["node_id"] == "ibitus-dogfood-vm", after_ota_node
assert after_ota_node["secure_boot_enabled"] is True, after_ota_node
after_ota_vols = json.loads(os.environ["DF_AFTER_OTA_VOLS"])
assert any(v["volume_id"] == "dogfood-vol" for v in after_ota_vols), after_ota_vols
after_ota_pisasu = json.loads(os.environ["DF_AFTER_OTA_PISASU"])
assert after_ota_pisasu.get("active_slot") in ("SLOT_ID_B", "B", "b", 2), f"expected Slot B after OTA reboot, got: {after_ota_pisasu}"
active_b = [
    s for s in after_ota_pisasu.get("slots", [])
    if s.get("active") is True and s.get("slot") == after_ota_pisasu.get("active_slot")
]
assert len(active_b) == 1, f"expected 1 active Slot B, got: {after_ota_pisasu}"
assert len(expected_hash) == 64 and active_b[0].get("verity_root_hash", "").lower() == expected_hash, (
    f"Slot B verity root hash mismatch: expected={expected_hash}, got={after_ota_pisasu}"
)
after_ota_jwt = json.loads(os.environ["DF_AFTER_OTA_JWT"])["token"]
assert after_ota_jwt.count(".") == 2, after_ota_jwt

print(
    f"PASS [Dogfood 7-Cotis E2E]: boot={boot_secs:.3f}s (<10s), "
    f"ipisd_rss={rss / (1024 * 1024):.2f} MiB (<8 MiB), "
    f"system_cotes=7/7 non-root running, tier1_pid={started['pid']}, "
    f"lsm_denials={len(lsm)}, pisasud_sysext_mount_unmount=VERIFIED, "
    f"pisasud_ota_slot_b_reboot={after_ota_pisasu.get('active_slot')}, "
    f"verity_hash_exact=VERIFIED, tpm_unseal_post_reboot=VERIFIED, "
    f"slot_b_aron_jwt_policy_authorize=VERIFIED, "
    f"ext4_cross_reboot_persistence=VERIFIED!"
)
PY

# Stop QEMU cleanly and inspect ext4 state partition offline via debugfs.
if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
fi
QEMU_PID=""

STATE_DUMP="${OUT_DIR}/state-post-reboot.ext4"
read -r state_start state_sectors < <(
    sfdisk --json "${OUT_DIR}/ibitus-disk.img" | python3 -c '
import json, sys
data = json.load(sys.stdin)
parts = {p["name"]: p for p in data["partitiontable"]["partitions"] if "name" in p}
p = parts["state"]
print(p["start"], p["size"])
'
)
min_state_sectors=$((3 * 1024 * 1024 * 2))
if [ "${state_sectors}" -lt "${min_state_sectors}" ]; then
    echo "ERROR: state partition (${state_sectors} sectors) smaller than 3 GiB" >&2
    exit 1
fi
python3 - "${OUT_DIR}/ibitus-disk.img" "${STATE_DUMP}" "${state_start}" "${state_sectors}" <<'PY'
import sys

src_path, dst_path, start_sec, count_sec = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
total = count_sec * 512
chunk_size = 1024 * 1024
zeros = b"\x00" * chunk_size
remaining = total
off = 0
with open(src_path, "rb") as src, open(dst_path, "wb") as dst:
    dst.truncate(total)
    src.seek(start_sec * 512)
    while remaining > 0:
        n = min(chunk_size, remaining)
        buf = src.read(n)
        if not buf:
            break
        if (buf != zeros) if len(buf) == chunk_size else any(buf):
            dst.seek(off)
            dst.write(buf)
        off += len(buf)
        remaining -= len(buf)
PY
DEBUGFS_BIN="$(command -v debugfs || echo /usr/sbin/debugfs)"
sealed_stat="$("${DEBUGFS_BIN}" -R "stat /aron/jwt-signer.sealed" "${STATE_DUMP}" 2>&1)"
if ! grep -Eq 'Size:[[:space:]]+[1-9][0-9]*' <<< "${sealed_stat}"; then
    echo "ERROR: /aron/jwt-signer.sealed missing or empty on state partition:" >&2
    printf '%s\n' "${sealed_stat}" >&2
    exit 1
fi
pkcs8_stat="$("${DEBUGFS_BIN}" -R "stat /aron/jwt-signer.pkcs8" "${STATE_DUMP}" 2>&1 || true)"
if grep -q "Inode:" <<< "${pkcs8_stat}"; then
    echo "ERROR: unencrypted /aron/jwt-signer.pkcs8 unexpectedly present on state partition!" >&2
    exit 1
fi
server_key_stat="$("${DEBUGFS_BIN}" -R "stat /oquenad/server.key" "${STATE_DUMP}" 2>&1 || true)"
if ! grep -q "Inode:" <<< "${server_key_stat}"; then
    echo "ERROR: /oquenad/server.key missing from state partition!" >&2
    exit 1
fi
rm -f "${STATE_DUMP}"
echo "PASS [Dogfood TPM custody]: jwt-signer.sealed present, jwt-signer.pkcs8 absent, server.key stored only on ext4 state!"

sleep 0.2
for marker in \
    "ipisd: efivarfs mounted (ro)" \
    "ipisd: esp mounted (/boot/efi)" \
    "ipisd: pcr-policy staged for arond" \
    "ipisd: state partition mounted (ext4)" \
    "ipisd: started 7 System Cotes" \
    "ipisd: executing graceful reboot" \
    "oquenad: ready (node_id=ibitus-dogfood-vm, trust_domain=ibitus.internal)"; do
    if ! grep -Fq "${marker}" "${SERIAL_LOG}"; then
        echo "ERROR: missing serial marker '${marker}' in ${SERIAL_LOG}" >&2
        cat "${SERIAL_LOG}" >&2
        exit 1
    fi
done
graceful_reboots="$(grep -Fc "ipisd: executing graceful reboot" "${SERIAL_LOG}" 2>/dev/null || true)"
if [ "${graceful_reboots}" -lt 2 ]; then
    echo "ERROR: expected >= 2 graceful reboots (oquenad + pisasud), got ${graceful_reboots}" >&2
    cat "${SERIAL_LOG}" >&2
    exit 1
fi
if grep -Fq "Kernel panic" "${SERIAL_LOG}"; then
    echo "ERROR: Kernel panic detected in ${SERIAL_LOG}" >&2
    cat "${SERIAL_LOG}" >&2
    exit 1
fi

echo "PASS [Dogfood negative guardrails]: ${untrusted_err%%$'\n'*} | ${untrusted_oci_err%%$'\n'*} | ${io_uring_oci_err%%$'\n'*} | ${sys_debug_err%%$'\n'*}"
echo "PASS: Full 7-Cotis Dogfood MVP end-to-end & reboot persistence verification succeeded!"
