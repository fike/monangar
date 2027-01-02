#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end live QEMU/KVM + OVMF Secure Boot + swtpm LUKS2 TPM 2.0 PCR-unseal boot,
# LUKS2-then-watchdog-before-System-Cotes ordering, cross-reboot persistence, and delegated PID 1 ResetNode
# cryptographic wipe verification (fike/ibitus-os#149).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_LUKS2_HOST_PORT:-19543}"
BOOT_TIMEOUT_SECS="${IBITUS_LUKS2_TIMEOUT:-60}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"

OUT_DIR="${REPO_ROOT}/out/luks2-e2e"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_1="${OUT_DIR}/boot1-measure.log"
SERIAL_2="${OUT_DIR}/boot2-luks2.log"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"
LUKS_KEY_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Verifies live LUKS2 TPM 2.0 PCR-bound ([7,11,12]) unseal boot, LUKS2-then-watchdog-before-Cotes
ordering, cross-reboot encrypted persistence, and delegated PID 1 ResetNode wipe in QEMU/KVM.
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
    echo "[dry-run] Would build hardened kernel, static-pie musl daemons + ibitus-cryptsetup + storage-utils, and host ibctl/ibitus-cryptsetup"
    echo "[dry-run] Would boot QEMU/KVM Boot 1 to measure live PCRs 7, 11, 12 via ibctl aron quote"
    echo "[dry-run] Would seal LUKS2 key via ibitus-cryptsetup seal-tpm2 --swtpm-sock, inject state-luks.sealed on ESP, encrypt ext4 into LUKS2 GPT partition 6"
    echo "[dry-run] Would boot QEMU/KVM Boot 2 (--watchdog --allow-reboot), verify LUKS2->watchdog->System Cotes ordering, cross-reboot persistence on Boot 3, and delegated ResetNode wipe"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 sfdisk mkfs.ext4 mmd mcopy mdir swtpm swtpm_ioctl cryptsetup; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
SNAKEOIL_TMP_KEY=""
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
            if kill -0 "${pid}" 2>/dev/null; then
                kill -9 "${pid}" 2>/dev/null || true
            fi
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
    stop_swtpm
    if [ -n "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
    if [ -n "${LUKS_KEY_FILE}" ]; then
        rm -f "${LUKS_KEY_FILE}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> Step 1/6: Ensuring kernel, ntpd-rs, static-pie daemons, storage-utils, and host tools"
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
mkdir -p "${PKI_DIR}" "${ROOTFS_DIR}/usr/libexec/ibitus" "${ROOTFS_DIR}/usr/sbin" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" "${ROOTFS_DIR}/boot/efi" \
    "${ROOTFS_DIR}/var/lib/ibitus" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/run" "${ROOTFS_DIR}/tmp" \
    "${OUT_DIR}/state-seed-input/oquenad" "${OUT_DIR}/state-seed-input/ota" "${TPM_STATE}"
chmod 700 "${PKI_DIR}"

echo "==> Step 2/6: Generating ephemeral mTLS PKI and staging full 7-Cotis zero-shell rootfs"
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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/luks2-e2e
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS LUKS2 E2E Root CA" -out "${PKI_DIR}/ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
for name in server operator; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/${name}.key" 2>/dev/null
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "/CN=${name}.ibitus.internal" -out "${PKI_DIR}/${name}.csr"
    openssl x509 -req -sha256 -days 7 -in "${PKI_DIR}/${name}.csr" \
        -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
        -extfile "${PKI_DIR}/${name}.ext" -out "${PKI_DIR}/${name}.pem" 2>/dev/null
done
openssl genpkey -algorithm ED25519 -out "${PKI_DIR}/ota-signer.key" 2>/dev/null
chmod 600 "${PKI_DIR}/ota-signer.key"
openssl ecparam -name prime256v1 -genkey -noout | \
    openssl pkcs8 -topk8 -nocrypt -outform DER -out "${PKI_DIR}/pcr-policy.pk8.der"
chmod 600 "${PKI_DIR}/pcr-policy.pk8.der"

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
for util in ibitus-dm-crypt losetup veritysetup blkdiscard; do
    install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${ROOTFS_DIR}/usr/sbin/${util}"
done

install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
python3 - "${PKI_DIR}/ota-signer.key" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ota-signers.json" "luks2-ota-1" <<'PY'
import base64, json, subprocess, sys
key_path, out_path, key_id = sys.argv[1:4]
der = subprocess.check_output(["openssl", "pkey", "-in", key_path, "-pubout", "-outform", "DER"])
raw = der[-32:]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"signers": {key_id: base64.b64encode(raw).decode("ascii")}}, fh)
PY
chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/certs/ota-signers.json"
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
args = ["--uds", "/run/ibitus/arond/arond.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--tpmrm", "/dev/tpmrm0", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--state-dir", "/var/lib/ibitus", "--trust-domain", "ibitus.internal", "--node-id", "ibitus-luks2-vm", "--gateway-peer-uid", "1001", "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl", "--ntp-config", "/usr/lib/ibitus/ntp.toml", "--allow-unsynced-rtc"]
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
args = ["--uds", "/run/ibitus/pisasud/pisasud.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--os-version", "0.3.0", "--verity-root-hash", "auto", "--power-request-path", "/run/ibitus/power-pisasud/power.request", "--ota-trust-anchors", "/usr/lib/ibitus/certs/ota-signers.json", "--ota-file-root", "/var/lib/ibitus/ota", "--esp-linux-dir", "/boot/efi/EFI/Linux"]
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
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--server-cert", "/usr/lib/ibitus/certs/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--node-id", "ibitus-luks2-vm", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--reset-request-path", "/run/ibitus/power/reset.request", "--luks-device", "/dev/vda6", "--require-pq", "true", "--allow-host-reboot"]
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
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${OUT_DIR}/state-seed-input" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-poc1:eth0:off" \
    --out-dir "${OUT_DIR}"

EXPECTED_ROOT_HASH="$(tr -d '[:space:]' < "${OUT_DIR}/ibitus-rootfs.roothash")"
"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id luks2-pcr-1 \
    --uki "slot-a=${OUT_DIR}/ibitus-slot-a.efi" \
    --out "${OUT_DIR}/pcr-policy-slot-a.json"
"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id luks2-pcr-1 \
    --uki "slot-b=${OUT_DIR}/ibitus-slot-b.efi" \
    --out "${OUT_DIR}/pcr-policy-slot-b.json" \
    --entry-out "${OUT_DIR}/pcr-policy-entry-b.json"

install -m 0644 "${OUT_DIR}/ibitus-rootfs.erofs" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.erofs"
install -m 0644 "${OUT_DIR}/ibitus-rootfs.verity" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.verity"
install -m 0644 "${OUT_DIR}/ibitus-slot-b.efi" "${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi"
python3 - "${PKI_DIR}/ota-signer.key" "luks2-ota-1" "${EXPECTED_ROOT_HASH}" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.erofs" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.verity" \
    "${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi" \
    "${OUT_DIR}/pcr-policy-entry-b.json" \
    "${OUT_DIR}/state-seed-input/ota/manifest.json" <<'PY'
import base64, hashlib, json, os, subprocess, sys, tempfile, time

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
    "target_version": "0.3.0-luks2-b",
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
    for fn in (in_name, sig_name):
        if os.path.exists(fn):
            os.remove(fn)
with open(out_p, "w", encoding="utf-8") as fh:
    json.dump({"key_id": key_id, "signature_b64": sig_b64, "manifest": manifest}, fh)
PY
chmod 0644 "${OUT_DIR}/state-seed-input/ota/manifest.json"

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

echo "==> Step 3/6: Boot 1 — measuring live OVMF/UKI PCRs 7, 11, 12 via aron quote"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --reset-vars \
    --watchdog \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_1}" 2>&1 &
QEMU_PID=$!
wait_for_api "${SERIAL_1}" >/dev/null
quote_json="$(run_ibctl_op --output json aron quote)"
read -r PCR7 PCR11 PCR12 < <(python3 -c '
import json, sys
pv = json.loads(sys.argv[1])["pcr_values"]
print(pv["7"], pv["11"], pv["12"])
' "${quote_json}")
kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm
echo "  measured PCRs: 7=${PCR7:0:12}.. 11=${PCR11:0:12}.. 12=${PCR12:0:12}.."
python3 - "${OUT_DIR}/pcr-policy-slot-a.json" "${PCR11}" <<'PY'
import hashlib, json, sys
bundle = json.load(open(sys.argv[1], "r", encoding="utf-8"))
live_raw = sys.argv[2].lower()
live_digest = hashlib.sha256(bytes.fromhex(live_raw)).hexdigest()
expected = bundle["entries"][0]["pcr_digest_hex"].lower()
print(f"  signed Slot A pcr_digest={expected[:12]}.. (SHA256(live PCR11)={live_digest[:12]}..)")
assert expected == live_digest, f"PCR 11 policy digest mismatch: signed={expected} sha256(live)={live_digest}"
PY

echo "==> Step 4/6: Sealing LUKS2 passphrase as IBTPMv3 PolicyAuthorize ([7,12] pinned, [11] authorized) and encrypting GPT partition 6"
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
    --pcr-policy "${OUT_DIR}/pcr-policy-slot-a.json" \
    --pcr "7=${PCR7}" \
    --pcr "12=${PCR12}" \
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
mcopy -i "${ESP_IMG}" "${SEALED_BLOB}" ::/EFI/ibitus/state-luks.sealed
mcopy -i "${ESP_IMG}" "${OUT_DIR}/pcr-policy-slot-a.json" ::/EFI/ibitus/pcr-policy.json
dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${ESP_IMG}"

# Format LUKS2 container and encrypt a seeded ext4 payload rootlessly.
STATE_BYTES=$((STATE_SECTORS * 512))
LUKS_IMG="${OUT_DIR}/state.luks2"
EXT4_IMG="${OUT_DIR}/state.ext4"
truncate -s "${STATE_BYTES}" "${LUKS_IMG}"
/usr/sbin/cryptsetup luksFormat \
    --type luks2 \
    --batch-mode \
    --cipher aes-xts-plain64 \
    --key-size 512 \
    --hash sha256 \
    --pbkdf pbkdf2 \
    --pbkdf-force-iterations 1000 \
    --uuid "66666666-7777-4888-8999-aaaaaaaaaaaa" \
    --label ibitus-state \
    --key-file "${LUKS_KEY_FILE}" \
    "${LUKS_IMG}" >/dev/null

DATA_OFFSET_BYTES="$(python3 - "${LUKS_IMG}" <<'PY'
import json, struct, sys
with open(sys.argv[1], "rb") as fh:
    bin_hdr = fh.read(4096)
    hdr_size = struct.unpack(">Q", bin_hdr[8:16])[0]
    raw_json = fh.read(hdr_size - 4096)
doc = json.loads(raw_json.split(b"\x00", 1)[0])
print(int(doc["segments"]["0"]["offset"]))
PY
)"
PAYLOAD_BYTES=$((STATE_BYTES - DATA_OFFSET_BYTES))
truncate -s "${PAYLOAD_BYTES}" "${EXT4_IMG}"
mkfs.ext4 -q -F -L ibitus-state -d "${OUT_DIR}/state-seed-input" "${EXT4_IMG}" >/dev/null
"${HOST_CRYPTSETUP}" encrypt-payload --key-file "${LUKS_KEY_FILE}" --input "${EXT4_IMG}" --output "${LUKS_IMG}"
ibitus_write_sparse_partition "${LUKS_IMG}" "${DISK_IMG}" "${STATE_START}"
rm -f "${EXT4_IMG}" "${LUKS_IMG}"

echo "==> Step 5/6: Boot 2 (LUKS2 TPM unseal) + Boot 3 (cross-reboot persistence) with watchdog"
"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --allow-reboot \
    --watchdog \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_2}" 2>&1 &
QEMU_PID=$!
wait_for_api "${SERIAL_2}" >/dev/null

# Wait for pisasud socket readiness.
storage_status_json=""
for _ in $(seq 1 75); do
    if storage_status_json="$(run_ibctl_op --output json storage status 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
python3 - "${storage_status_json}" <<'PY'
import json, sys
st = json.loads(sys.argv[1])
assert st["encrypted"] is True, st
assert st["tpm_pcr_sealed"] is True, st
assert st["filesystem"] == "ext4", st
print(f"  Boot 2 LUKS2 verified: uuid={st['luks_uuid']}, pcrs={st['tpm_pcr_indices']}")
PY

run_ibctl_op --output json storage create-volume --name luks-persist-vol --size-bytes 1048576 >/dev/null
run_ibctl_op --output json node reboot --reason "luks2-cross-reboot" --yes >/dev/null

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while true; do
    luks_mounts="$(grep -c "ipisd: state partition mounted (luks2+ext4)" "${SERIAL_2}" 2>/dev/null || true)"
    if [ "${luks_mounts}" -ge 2 ]; then
        break
    fi
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited instead of rebooting into Boot 3. Serial log:" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: timed out waiting for Boot 3 LUKS2 unlock. Serial log:" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
done
wait_for_api "${SERIAL_2}" >/dev/null
vols_after=""
for _ in $(seq 1 75); do
    if vols_after="$(run_ibctl_op --output json storage volumes 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
python3 -c '
import json, sys
vols = json.loads(sys.argv[1])
assert any(v["volume_id"] == "luks-persist-vol" for v in vols), vols
print("  Boot 3 cross-reboot LUKS2 persistence verified!")
' "${vols_after}"

# Boot 4: Stage & commit Slot B OTA preserving IBTPMv3 LUKS2 unlock and arond JWT custody (#172).
run_ibctl_op --output json pisasu confirm-boot --notes "luks2-pre-ota" >/dev/null
luks_ota_stage="$(run_ibctl_op --output json pisasu stage \
    --uri file:///var/lib/ibitus/ota/manifest.json \
    --verity-hash "${EXPECTED_ROOT_HASH}")"
luks_ota_saga="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["staged"] is True, d; print(d["saga_id"])' "${luks_ota_stage}")"
run_ibctl_op --output json pisasu commit --saga-id "${luks_ota_saga}" --reboot --yes >/dev/null

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while true; do
    luks_mounts="$(grep -c "ipisd: state partition mounted (luks2+ext4)" "${SERIAL_2}" 2>/dev/null || true)"
    if [ "${luks_mounts}" -ge 3 ]; then
        break
    fi
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited instead of rebooting into Boot 4 (Slot B LUKS2). Serial log:" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: timed out waiting for Boot 4 (Slot B LUKS2 unlock). Serial log:" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
done
wait_for_api "${SERIAL_2}" >/dev/null
vols_slot_b=""
for _ in $(seq 1 75); do
    if vols_slot_b="$(run_ibctl_op --output json storage volumes 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
pisasu_slot_b="$(run_ibctl_op --output json pisasu status)"
jwt_slot_b="$(run_ibctl_op --output json aron mint-jwt --audience luks2-slot-b --subject-cotis-id probe-01)"
python3 - "${vols_slot_b}" "${pisasu_slot_b}" "${jwt_slot_b}" <<'PY'
import json, sys
vols = json.loads(sys.argv[1])
st = json.loads(sys.argv[2])
jwt = json.loads(sys.argv[3])["token"]
assert any(v["volume_id"] == "luks-persist-vol" for v in vols), vols
assert st.get("active_slot") in ("SLOT_ID_B", "B", "b", 2), st
assert jwt.count(".") == 2, jwt
print("  Boot 4 Slot B IBTPMv3 LUKS2 unseal + persistence + aron JWT verified!")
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
echo "  LUKS2->watchdog->System Cotes ordering verified (luks2=${luks_line} < watchdog=${wdt_line} < cotes=${cotes_line})!"

echo "==> Step 6/6: Live delegated PID 1 ResetNode cryptographic wipe verification"
reset_resp="$(run_ibctl_op --output json node reset \
    --wipe-state true \
    --clear-tpm-seal true \
    --reboot-to-maintenance \
    --confirm-token "RESET:ibitus-luks2-vm" \
    --reason "luks2-e2e-wipe")"
python3 -c 'import json,sys; r=json.loads(sys.argv[1]); assert r["accepted"] is True, r' "${reset_resp}"

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while true; do
    if grep -Fq "ipisd: executing privileged reset" "${SERIAL_2}" && \
       { [ "$(grep -c "ipisd: mounts ready" "${SERIAL_2}" 2>/dev/null || true)" -ge 4 ] || ! kill -0 "${QEMU_PID}" 2>/dev/null; }; then
        break
    fi
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: timed out waiting for PID 1 privileged reset to finish and reboot. Serial log:" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
done

kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

# Verify offline that LUKS2 primary/secondary headers on GPT partition 6 were wiped and ESP sealed blob removed.
python3 - "${DISK_IMG}" "${STATE_START}" <<'PY'
import sys
disk, start_sec = sys.argv[1], int(sys.argv[2])
with open(disk, "rb") as fh:
    fh.seek(start_sec * 512)
    hdr = fh.read(65536)
assert hdr[0:6] != b"LUKS\xba\xbe", "LUKS2 primary header still intact after delegated ResetNode!"
assert hdr[16384:16390] != b"SKUL\xba\xbe", "LUKS2 secondary header still intact after delegated ResetNode!"
print("  LUKS2 primary & secondary headers cryptographically erased!")
PY
esp_check="$(mdir -i "${DISK_IMG}@@$((ESP_START * 512))" ::/EFI/ibitus 2>&1 || true)"
if grep -qi "state-luks.sealed" <<< "${esp_check}"; then
    echo "ERROR: EFI/ibitus/state-luks.sealed still present after delegated ResetNode!" >&2
    exit 1
fi
echo "PASS: Full live QEMU/KVM LUKS2 TPM-unseal, watchdog ordering, persistence & delegated ResetNode wipe succeeded!"
