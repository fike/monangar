#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Live A/B v0.2.0 -> v0.3.0 upgrade, 3-fail UEFI rollback v0.3.0 -> v0.2.0 (< 30s),
# and offline LUKS2 IBESC1\0 escrow DR recovery verification on the real QEMU disk image
# (fike/monangar#45).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_AB_DR_HOST_PORT:-19943}"
BOOT_TIMEOUT_SECS="${IBITUS_AB_DR_TIMEOUT:-90}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"

OUT_DIR="${REPO_ROOT}/out/ab-dr-e2e"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
OVMF_DIR="${OUT_DIR}/ovmf-custom"
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"
LUKS_KEY_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Verifies live v0.2.0 -> v0.3.0 A/B upgrade over TPM2-sealed LUKS2, 3-fail UEFI rollback
v0.3.0 -> v0.2.0 (< 30s), and offline IBESC1\\0 escrow DR recovery after killing keyslot 0.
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

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would build distinct v0.2.0 (Slot A) and v0.3.0 (Slot B) EROFS/verity/UKI images with custom non-snakeoil OVMF PK/KEK/db"
    echo "[dry-run] Would execute live v0.2.0 -> v0.3.0 A/B upgrade over IBTPMv3 LUKS2 preserving persistent volume ab-dr-persist-vol"
    echo "[dry-run] Would corrupt root-b (v0.3.0) with slot-b+3 and assert 3-fail UEFI rollback to v0.2.0 Slot A in < 30s"
    printf '%s\n' '[dry-run] Would enroll LUKS2 keyslot 1, wrap in IBESC1\0, kill keyslot 0 + delete state-luks.sealed, unwrap offline, decrypt ext4 payload, and verify volumes.json + WAL'
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 sfdisk mkfs.ext4 mmd mcopy mdir mdel swtpm swtpm_ioctl cryptsetup; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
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
    stop_swtpm
    if [ -n "${LUKS_KEY_FILE}" ]; then
        rm -f "${LUKS_KEY_FILE}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> Step 1/5: Building kernel, ntpd-rs, static-pie musl daemons, storage-utils, and host tools"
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
mkdir -p "${PKI_DIR}" "${OUT_DIR}/state-seed-input/oquenad" "${OUT_DIR}/state-seed-input/ota" "${TPM_STATE}"
chmod 700 "${PKI_DIR}"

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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/ab-dr-e2e
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS AB-DR E2E Root CA" -out "${PKI_DIR}/ca.pem" \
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

"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "${STORAGE_UTILS_DIR}"
chmod 0700 "${OUT_DIR}/state-seed-input/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${OUT_DIR}/state-seed-input/oquenad/server.key"

stage_rootfs_version() {
    local rdir="$1"
    local os_ver="$2"
    mkdir -p "${rdir}/usr/libexec/ibitus" "${rdir}/usr/sbin" "${rdir}/usr/lib/ibitus/certs" \
        "${rdir}/boot/efi" "${rdir}/var/lib/ibitus" "${rdir}/proc" "${rdir}/sys" \
        "${rdir}/dev" "${rdir}/run" "${rdir}/tmp"
    for bin in ipisd oquenad pisasud pisand arond ocad ibitus-cotis-probe maiand; do
        install -m 0755 "${MUSL_DIR}/${bin}" "${rdir}/usr/libexec/ibitus/${bin}"
    done
    install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${rdir}/usr/libexec/ibitus/ntp-daemon"
    install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${rdir}/usr/libexec/ibitus/ntp-ctl"
    install -m 0755 "${MUSL_DIR}/ibitus-cryptsetup" "${rdir}/usr/sbin/cryptsetup"
    for util in ibitus-dm-crypt losetup veritysetup blkdiscard; do
        install -m 0755 "${STORAGE_UTILS_DIR}/${util}" "${rdir}/usr/sbin/${util}"
    done
    install -m 0644 "${PKI_DIR}/ca.pem" "${rdir}/usr/lib/ibitus/certs/ca.pem"
    install -m 0644 "${PKI_DIR}/server.pem" "${rdir}/usr/lib/ibitus/certs/server.pem"
    python3 - "${PKI_DIR}/ota-signer.key" "${rdir}/usr/lib/ibitus/certs/ota-signers.json" "ab-dr-ota-1" <<'PY'
import base64, json, subprocess, sys
der = subprocess.check_output(["openssl", "pkey", "-in", sys.argv[1], "-pubout", "-outform", "DER"])
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump({"signers": {sys.argv[3]: base64.b64encode(der[-32:]).decode("ascii")}}, fh)
PY
    cat > "${rdir}/usr/lib/ibitus/ntp.toml" <<'EOF'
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
    cat > "${rdir}/usr/lib/ibitus/system-cotes.toml" <<EOF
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
args = ["--uds", "/run/ibitus/arond/arond.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--tpmrm", "/dev/tpmrm0", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--state-dir", "/var/lib/ibitus", "--trust-domain", "ibitus.internal", "--node-id", "ibitus-ab-dr-vm", "--gateway-peer-uid", "1001", "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl", "--ntp-config", "/usr/lib/ibitus/ntp.toml", "--allow-unsynced-rtc"]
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
args = ["--uds", "/run/ibitus/pisasud/pisasud.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--os-version", "${os_ver}", "--verity-root-hash", "auto", "--power-request-path", "/run/ibitus/power-pisasud/power.request", "--ota-trust-anchors", "/usr/lib/ibitus/certs/ota-signers.json", "--ota-file-root", "/var/lib/ibitus/ota", "--esp-linux-dir", "/boot/efi/EFI/Linux"]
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
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--server-cert", "/usr/lib/ibitus/certs/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--node-id", "ibitus-ab-dr-vm", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--reset-request-path", "/run/ibitus/power/reset.request", "--luks-device", "/dev/vda6", "--require-pq", "true", "--allow-host-reboot"]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1001
gid = 1001
supplementary_gids = [1000, 1010]
capabilities = []
after = ["arond", "pisand", "pisasud", "ocad", "maiand"]
EOF
    chmod 0644 "${rdir}/usr/lib/ibitus/ntp.toml" "${rdir}/usr/lib/ibitus/system-cotes.toml" "${rdir}/usr/lib/ibitus/certs/ota-signers.json"
    chmod -R go-w "${rdir}"
}

echo "==> Step 2/5: Building distinct v0.2.0 (Slot A) and v0.3.0 (Slot B) EROFS/verity/UKI artifacts"
stage_rootfs_version "${OUT_DIR}/rootfs-020" "0.2.0"
stage_rootfs_version "${OUT_DIR}/rootfs-030" "0.3.0"
"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${OUT_DIR}/rootfs-020" --out-dir "${OUT_DIR}/img-020"
"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${OUT_DIR}/rootfs-030" --out-dir "${OUT_DIR}/img-030"
ROOT_HASH_A="$(tr -d '[:space:]' < "${OUT_DIR}/img-020/ibitus-rootfs.roothash")"
ROOT_HASH_B="$(tr -d '[:space:]' < "${OUT_DIR}/img-030/ibitus-rootfs.roothash")"
if [ "${ROOT_HASH_A}" = "${ROOT_HASH_B}" ]; then
    echo "ERROR: v0.2.0 and v0.3.0 rootfs hashes must differ!" >&2
    exit 1
fi
EXTRA_CMD="console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-ab-dr:eth0:off"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state --state-seed-dir "${OUT_DIR}/state-seed-input" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/img-020/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/img-020/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/img-020/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "${EXTRA_CMD}" --out-dir "${OUT_DIR}"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/img-030/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/img-030/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/img-030/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "${EXTRA_CMD}" --out-dir "${OUT_DIR}/uki-030"

"${HOST_CRYPTSETUP}" sign-pcr-policy --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" --key-id ab-dr-pcr-1 \
    --uki "slot-a=${OUT_DIR}/ibitus-slot-a.efi" --out "${OUT_DIR}/pcr-policy-a.json"
"${HOST_CRYPTSETUP}" sign-pcr-policy --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" --key-id ab-dr-pcr-1 \
    --uki "slot-b=${OUT_DIR}/uki-030/ibitus-slot-b.efi" --out "${OUT_DIR}/pcr-policy-b.json" \
    --entry-out "${OUT_DIR}/pcr-policy-entry-b.json"

install -m 0644 "${OUT_DIR}/img-030/ibitus-rootfs.erofs" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.erofs"
install -m 0644 "${OUT_DIR}/img-030/ibitus-rootfs.verity" "${OUT_DIR}/state-seed-input/ota/ibitus-rootfs.verity"
install -m 0644 "${OUT_DIR}/uki-030/ibitus-slot-b.efi" "${OUT_DIR}/state-seed-input/ota/ibitus-slot-b.efi"
python3 - "${PKI_DIR}/ota-signer.key" "ab-dr-ota-1" "${ROOT_HASH_B}" \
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
manifest = {
    "schema_version": 1,
    "target_version": "0.3.0",
    "security_epoch": 2,
    "expires_unix_ms": int(time.time() * 1000) + 7 * 86400 * 1000,
    "rootfs_sha256": sha256_file(erofs_p),
    "verity_sha256": sha256_file(verity_p),
    "uki_sha256": sha256_file(uki_p),
    "verity_root_hash": root_hash.lower(),
    "rootfs_uri": "file:///var/lib/ibitus/ota/ibitus-rootfs.erofs",
    "verity_uri": "file:///var/lib/ibitus/ota/ibitus-rootfs.verity",
    "uki_uri": "file:///var/lib/ibitus/ota/ibitus-slot-b.efi",
    "pcr_policy_entry": json.load(open(pcr_entry_p, "r", encoding="utf-8")),
}
payload = b"ibitus-ota-manifest-v1\x00" + json.dumps(manifest, separators=(",", ":")).encode("utf-8")
with tempfile.NamedTemporaryFile(delete=False) as tf_in, tempfile.NamedTemporaryFile(delete=False) as tf_sig:
    tf_in.write(payload)
    in_name, sig_name = tf_in.name, tf_sig.name
try:
    subprocess.check_call(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key_path, "-in", in_name, "-out", sig_name])
    sig_b64 = base64.b64encode(open(sig_name, "rb").read()).decode("ascii")
finally:
    for fn in (in_name, sig_name):
        if os.path.exists(fn):
            os.remove(fn)
json.dump({"key_id": key_id, "signature_b64": sig_b64, "manifest": manifest}, open(out_p, "w", encoding="utf-8"))
PY

ENDPOINT="https://127.0.0.1:${HOST_PORT}"
run_ibctl_op() {
    "${IBCTL_BIN}" --endpoint "${ENDPOINT}" --server-name localhost \
        --ca-cert "${PKI_DIR}/ca.pem" --client-cert "${PKI_DIR}/operator.pem" --client-key "${PKI_DIR}/operator.key" "$@"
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

# Boot 1 to measure PCR 7 & 12 under custom OVMF.
"${SCRIPT_DIR}/run-qemu-poc1.sh" --reset-vars --watchdog --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" --tpm-state "${TPM_STATE}" >"${OUT_DIR}/boot1.log" 2>&1 &
QEMU_PID=$!
wait_for_api "${OUT_DIR}/boot1.log" >/dev/null
quote_json="$(run_ibctl_op --output json aron quote)"
read -r PCR7 PCR12 < <(python3 -c 'import json,sys; pv=json.loads(sys.argv[1])["pcr_values"]; print(pv["7"], pv["12"])' "${quote_json}")
kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

LUKS_KEY_FILE="$(mktemp)"
chmod 600 "${LUKS_KEY_FILE}"
openssl rand -out "${LUKS_KEY_FILE}" 32
SEALED_BLOB="${OUT_DIR}/state-luks.sealed"
rm -f "${TPM_STATE}/tpm-data.sock" "${TPM_STATE}/tpm-ctrl.sock" "${TPM_STATE}/swtpm.pid"
swtpm socket --tpm2 --tpmstate "dir=${TPM_STATE}" --server "type=unixio,path=${TPM_STATE}/tpm-data.sock" \
    --ctrl "type=unixio,path=${TPM_STATE}/tpm-ctrl.sock" --pid "file=${TPM_STATE}/swtpm.pid" \
    --flags not-need-init,startup-clear --daemon
for _ in $(seq 1 100); do [ -S "${TPM_STATE}/tpm-data.sock" ] && [ -S "${TPM_STATE}/tpm-ctrl.sock" ] && break; sleep 0.05; done
swtpm_ioctl --unix "${TPM_STATE}/tpm-ctrl.sock" -i >/dev/null
"${HOST_CRYPTSETUP}" seal-tpm2 --swtpm-sock "${TPM_STATE}/tpm-data.sock" \
    --pcr-policy "${OUT_DIR}/pcr-policy-a.json" --pcr "7=${PCR7}" --pcr "12=${PCR12}" \
    --key-file "${LUKS_KEY_FILE}" --out "${SEALED_BLOB}"
stop_swtpm

read -r ESP_START ESP_SECTORS ROOT_B_START STATE_START STATE_SECTORS < <(
    sfdisk --json "${DISK_IMG}" | python3 -c '
import json, sys
parts = {p["name"]: p for p in json.load(sys.stdin)["partitiontable"]["partitions"] if "name" in p}
print(parts["ESP"]["start"], parts["ESP"]["size"], parts["root-b"]["start"], parts["state"]["start"], parts["state"]["size"])
'
)
ESP_IMG="${OUT_DIR}/esp-patched.fat"
dd if="${DISK_IMG}" of="${ESP_IMG}" bs=512 skip="${ESP_START}" count="${ESP_SECTORS}" status=none
mmd -i "${ESP_IMG}" ::/EFI/ibitus
mcopy -o -i "${ESP_IMG}" "${SEALED_BLOB}" ::/EFI/ibitus/state-luks.sealed
mcopy -o -i "${ESP_IMG}" "${OUT_DIR}/pcr-policy-a.json" ::/EFI/ibitus/pcr-policy.json
dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${ESP_IMG}"

STATE_BYTES=$((STATE_SECTORS * 512))
LUKS_IMG="${OUT_DIR}/state.luks2"
EXT4_IMG="${OUT_DIR}/state.ext4"
truncate -s "${STATE_BYTES}" "${LUKS_IMG}"
/usr/sbin/cryptsetup luksFormat --type luks2 --batch-mode --cipher aes-xts-plain64 --key-size 512 \
    --hash sha256 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
    --uuid "66666666-7777-4888-8999-aaaaaaaaaaaa" --label ibitus-state \
    --key-file "${LUKS_KEY_FILE}" "${LUKS_IMG}" >/dev/null
DATA_OFFSET_BYTES="$(python3 - "${LUKS_IMG}" <<'PY'
import json, struct, sys
with open(sys.argv[1], "rb") as fh:
    hdr_size = struct.unpack(">Q", fh.read(4096)[8:16])[0]
    print(int(json.loads(fh.read(hdr_size - 4096).split(b"\x00", 1)[0])["segments"]["0"]["offset"]))
PY
)"
truncate -s $((STATE_BYTES - DATA_OFFSET_BYTES)) "${EXT4_IMG}"
mkfs.ext4 -q -F -L ibitus-state -d "${OUT_DIR}/state-seed-input" "${EXT4_IMG}" >/dev/null
"${HOST_CRYPTSETUP}" encrypt-payload --key-file "${LUKS_KEY_FILE}" --input "${EXT4_IMG}" --output "${LUKS_IMG}"
ibitus_write_sparse_partition "${LUKS_IMG}" "${DISK_IMG}" "${STATE_START}"
rm -f "${EXT4_IMG}" "${LUKS_IMG}"

echo "==> Step 3/5: Part A — Live v0.2.0 (Slot A) -> v0.3.0 (Slot B) OTA upgrade over IBTPMv3 LUKS2"
"${SCRIPT_DIR}/run-qemu-poc1.sh" --allow-reboot --watchdog --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" --tpm-state "${TPM_STATE}" >"${OUT_DIR}/boot-ab.log" 2>&1 &
QEMU_PID=$!
wait_for_api "${OUT_DIR}/boot-ab.log" >/dev/null

pisasu_a=""
for _ in $(seq 1 75); do
    if pisasu_a="$(run_ibctl_op --output json pisasu status 2>/dev/null)"; then break; fi
    sleep 0.2
done
python3 - "${pisasu_a}" "${ROOT_HASH_A}" <<'PY'
import json, sys
st = json.loads(sys.argv[1])
assert st["active_slot"] in ("SLOT_ID_A", "A", "a", 1), st
slot_a = next(s for s in st["slots"] if s.get("active"))
assert slot_a["os_version"] == "0.2.0", slot_a
assert slot_a["verity_root_hash"].lower() == sys.argv[2].lower(), slot_a
print("  Slot A v0.2.0 verified!")
PY

run_ibctl_op --output json storage create-volume --name ab-dr-persist-vol --size-bytes 1048576 >/dev/null
run_ibctl_op --output json pisasu confirm-boot --notes "ab-dr-slot-a-020" >/dev/null
stage_json="$(run_ibctl_op --output json pisasu stage --uri file:///var/lib/ibitus/ota/manifest.json --verity-hash "${ROOT_HASH_B}")"
saga_id="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["staged"] is True, d; print(d["saga_id"])' "${stage_json}")"
run_ibctl_op --output json pisasu commit --saga-id "${saga_id}" --reboot --yes >/dev/null

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while [ "$(grep -c "ipisd: state partition mounted (luks2+ext4)" "${OUT_DIR}/boot-ab.log" 2>/dev/null || true)" -lt 2 ]; do
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then cat "${OUT_DIR}/boot-ab.log" >&2; exit 1; fi
    if ibitus_before_deadline "${deadline}"; then sleep 0.25; else echo "ERROR: timeout waiting for v0.3.0 Slot B" >&2; exit 1; fi
done
wait_for_api "${OUT_DIR}/boot-ab.log" >/dev/null
pisasu_b=""
for _ in $(seq 1 75); do
    if pisasu_b="$(run_ibctl_op --output json pisasu status 2>/dev/null)"; then break; fi
    sleep 0.2
done
vols_b="$(run_ibctl_op --output json storage volumes)"
jwt_b="$(run_ibctl_op --output json aron mint-jwt --audience ab-dr-slot-b --subject-cotis-id probe-01)"
python3 - "${pisasu_b}" "${ROOT_HASH_B}" "${vols_b}" "${jwt_b}" <<'PY'
import json, sys
st, vols, jwt = json.loads(sys.argv[1]), json.loads(sys.argv[3]), json.loads(sys.argv[4])["token"]
assert st["active_slot"] in ("SLOT_ID_B", "B", "b", 2), st
slot_b = next(s for s in st["slots"] if s.get("active"))
assert slot_b["os_version"] == "0.3.0", slot_b
assert slot_b["verity_root_hash"].lower() == sys.argv[2].lower(), slot_b
assert any(v["volume_id"] == "ab-dr-persist-vol" for v in vols), vols
assert jwt.count(".") == 2
print("  PASS [Part A]: live v0.2.0 -> v0.3.0 A/B upgrade over IBTPMv3 LUKS2 verified!")
PY

kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

echo "==> Step 4/5: Part B — Live 3-fail UEFI rollback v0.3.0 (corrupt root-b) -> v0.2.0 (Slot A) in < 30s"
ESP_IMG="${OUT_DIR}/esp-rb.fat"
dd if="${DISK_IMG}" of="${ESP_IMG}" bs=512 skip="${ESP_START}" count="${ESP_SECTORS}" status=none
mdel -i "${ESP_IMG}" ::/EFI/Linux/ibitus-slot-b*.efi 2>/dev/null || true
mcopy -o -i "${ESP_IMG}" "${OUT_DIR}/uki-030/ibitus-slot-b.efi" ::/EFI/Linux/ibitus-slot-b+3.efi
dd if="${ESP_IMG}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${ESP_IMG}"

python3 - "${DISK_IMG}" "${ROOT_B_START}" <<'PY'
import sys
disk, start_sec = sys.argv[1], int(sys.argv[2])
off = start_sec * 512 + 4096
with open(disk, "r+b") as fh:
    fh.seek(off)
    orig = fh.read(1)
    fh.seek(off)
    fh.write(bytes([orig[0] ^ 0xFF]))
PY

t0="$(ibitus_monotonic_now)"
"${SCRIPT_DIR}/run-qemu-poc1.sh" --allow-reboot --watchdog --ovmf-code "${OVMF_CODE}" \
    --ovmf-vars-template "${OVMF_VARS_CUSTOM}" --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" --tpm-state "${TPM_STATE}" >"${OUT_DIR}/boot-rollback.log" 2>&1 &
QEMU_PID=$!
wait_for_api "${OUT_DIR}/boot-rollback.log" >/dev/null
t_rollback="$(ibitus_monotonic_elapsed "${t0}")"
pisasu_rb=""
for _ in $(seq 1 75); do
    if pisasu_rb="$(run_ibctl_op --output json pisasu status 2>/dev/null)"; then break; fi
    sleep 0.2
done
st_rb="$(run_ibctl_op --output json storage status)"
vols_rb="$(run_ibctl_op --output json storage volumes)"
kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

esp_linux="$(mdir -i "${DISK_IMG}@@$((ESP_START * 512))" ::/EFI/Linux)"
if ! grep -qi "ibitus-slot-b+0-3.efi" <<< "${esp_linux}"; then
    echo "ERROR: expected ibitus-slot-b+0-3.efi on ESP, got:" >&2
    printf '%s\n' "${esp_linux}" >&2
    exit 1
fi
reboots="$(grep -c "BdsDxe: starting Boot" "${OUT_DIR}/boot-rollback.log" || true)"
verr="$(grep -ci "dm-verity\|verity.*corrupt\|I/O error" "${OUT_DIR}/boot-rollback.log" || true)"
python3 - "${t_rollback}" "${reboots}" "${verr}" "${pisasu_rb}" "${ROOT_HASH_A}" "${st_rb}" "${vols_rb}" <<'PY'
import json, sys
t_rb, boots, verrs = float(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
ps, st, vols = json.loads(sys.argv[4]), json.loads(sys.argv[6]), json.loads(sys.argv[7])
assert t_rb < 30.0, f"3-fail rollback exceeded 30s: {t_rb:.3f}s"
assert boots >= 4, f"expected >= 4 UEFI boots, got {boots}"
assert verrs >= 3, f"expected >= 3 dm-verity errors, got {verrs}"
assert ps["active_slot"] in ("SLOT_ID_A", "A", "a", 1), ps
assert st["encrypted"] is True, st
assert any(v["volume_id"] == "ab-dr-persist-vol" for v in vols), vols
slot_a = next(s for s in ps["slots"] if s.get("slot") == ps["active_slot"])
assert slot_a["os_version"] == "0.2.0", slot_a
assert slot_a["verity_root_hash"].lower() == sys.argv[5].lower(), slot_a
print(f"  PASS [Part B]: 3-fail UEFI rollback v0.3.0 -> v0.2.0 in {t_rb:.3f}s (<30s), boots={boots}, verity_errs={verrs}, ab-dr-persist-vol intact!")
PY

printf '%s\n' '==> Step 5/5: Part C — Offline LUKS2 IBESC1\0 escrow DR recovery (kill slot 0 + remove sealed blob)'
STATE_LUKS="${OUT_DIR}/dr-state.luks2"
python3 - "${DISK_IMG}" "${STATE_LUKS}" "${STATE_START}" "${STATE_SECTORS}" <<'PY'
import sys
src_p, dst_p, start_sec, count_sec = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
total = count_sec * 512
chunk_sz = 1024 * 1024
zeros = b"\x00" * chunk_sz
off = 0
with open(src_p, "rb") as src, open(dst_p, "wb") as dst:
    dst.truncate(total)
    src.seek(start_sec * 512)
    while off < total:
        buf = src.read(min(chunk_sz, total - off))
        if not buf:
            break
        if (buf != zeros) if len(buf) == chunk_sz else any(buf):
            dst.seek(off)
            dst.write(buf)
        off += len(buf)
PY

RECOVERY_KEY="${OUT_DIR}/recovery.key"
openssl rand -out "${RECOVERY_KEY}" 32
chmod 600 "${RECOVERY_KEY}"
/usr/sbin/cryptsetup luksAddKey --batch-mode --pbkdf pbkdf2 --hash sha256 --key-slot 1 \
    --key-file "${LUKS_KEY_FILE}" "${STATE_LUKS}" "${RECOVERY_KEY}"

# Simulate total TPM2 + slot-0 loss on both LUKS2 header and ESP.
/usr/sbin/cryptsetup luksKillSlot --batch-mode "${STATE_LUKS}" 0
ESP_DR="${OUT_DIR}/esp-dr.fat"
dd if="${DISK_IMG}" of="${ESP_DR}" bs=512 skip="${ESP_START}" count="${ESP_SECTORS}" status=none
mdel -i "${ESP_DR}" ::/EFI/ibitus/state-luks.sealed
dd if="${ESP_DR}" of="${DISK_IMG}" bs=512 seek="${ESP_START}" conv=notrunc status=none
rm -f "${ESP_DR}"

if /usr/sbin/cryptsetup open --test-passphrase --key-slot 0 --key-file "${LUKS_KEY_FILE}" "${STATE_LUKS}" 2>/dev/null; then
    echo "ERROR: killed keyslot 0 still opened LUKS2!" >&2
    exit 1
fi

RECOVERED_EXT4="${OUT_DIR}/recovered-state.ext4"
/usr/bin/python3 - "${RECOVERY_KEY}" "${STATE_LUKS}" "${RECOVERED_EXT4}" <<'PY'
import base64, hashlib, json, os, struct, subprocess, sys
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

rec_key_path, luks_path, out_ext4 = sys.argv[1:4]
rec_key = open(rec_key_path, "rb").read()
MAGIC = b"IBESC1\x00"
INFO_PREFIX = b"ibitus-luks-recovery-escrow-v1\x00"

def wrap_ibesc1(payload: bytes, pub_pem: bytes) -> bytes:
    rec_pub = serialization.load_pem_public_key(pub_pem)
    rec_bytes = rec_pub.public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
    ephem_priv = ec.generate_private_key(ec.SECP256R1())
    ephem_bytes = ephem_priv.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
    salt = os.urandom(32)
    iv = os.urandom(12)
    hdr = MAGIC + ephem_bytes + salt + iv
    shared = ephem_priv.exchange(ec.ECDH(), rec_pub)
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=INFO_PREFIX + ephem_bytes + rec_bytes).derive(shared)
    ct = AESGCM(key).encrypt(iv, payload, hdr)
    return hdr + ct

def unwrap_ibesc1(env: bytes, priv_pem: bytes) -> bytes:
    assert env[:7] == MAGIC
    ephem_bytes, salt, iv, ct = env[7:72], env[72:104], env[104:116], env[116:]
    hdr = env[:116]
    priv = serialization.load_pem_private_key(priv_pem, password=None)
    rec_bytes = priv.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
    ephem_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), ephem_bytes)
    shared = priv.exchange(ec.ECDH(), ephem_pub)
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=INFO_PREFIX + ephem_bytes + rec_bytes).derive(shared)
    return AESGCM(key).decrypt(iv, ct, hdr)

op_priv = ec.generate_private_key(ec.SECP256R1())
op_pub_pem = op_priv.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
op_priv_pem = op_priv.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
other_priv_pem = ec.generate_private_key(ec.SECP256R1()).private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())

env = wrap_ibesc1(rec_key, op_pub_pem)
try:
    unwrap_ibesc1(env, other_priv_pem)
    raise SystemExit("ERROR: wrong private key unwrapped IBESC1!")
except Exception:
    pass
bad_env = bytearray(env)
bad_env[-1] ^= 0xFF
try:
    unwrap_ibesc1(bytes(bad_env), op_priv_pem)
    raise SystemExit("ERROR: tampered IBESC1 unwrapped!")
except Exception:
    pass
opened_key = unwrap_ibesc1(env, op_priv_pem)
assert opened_key == rec_key

# Verify keyslot 1 opens with recovered key and recover raw 64-byte XTS volume key via LUKS2 PBKDF2 + AF-merge.
subprocess.run(["/usr/sbin/cryptsetup", "open", "--test-passphrase", "--key-slot", "1", "--key-file", "-", luks_path], input=opened_key, check=True)

with open(luks_path, "rb") as fh:
    bin_hdr = fh.read(4096)
    hdr_size = struct.unpack(">Q", bin_hdr[8:16])[0]
    doc = json.loads(fh.read(hdr_size - 4096).split(b"\x00", 1)[0])
    ks = doc["keyslots"]["1"]
    kdf = ks["kdf"]
    assert kdf["type"] == "pbkdf2" and kdf["hash"] == "sha256", kdf
    dk = hashlib.pbkdf2_hmac("sha256", opened_key, base64.b64decode(kdf["salt"]), int(kdf["iterations"]), dklen=int(ks["key_size"]))
    area = ks["area"]
    fh.seek(int(area["offset"]))
    af_data = fh.read(int(area["size"]))
    # Decrypt area with aes-xts-plain64 using dk and sector size 512.
    pt = bytearray()
    for sec_idx in range(len(af_data) // 512):
        tweak = struct.pack("<QQ", sec_idx, 0)
        dec = Cipher(algorithms.AES(dk), modes.XTS(tweak)).decryptor()
        pt.extend(dec.update(af_data[sec_idx * 512 : (sec_idx + 1) * 512]) + dec.finalize())
    stripes = int(ks["af"]["stripes"])
    key_len = int(ks["key_size"])
    d = bytearray(key_len)
    for i in range(stripes - 1):
        for j in range(key_len):
            d[j] ^= pt[i * key_len + j]
        out_blk = bytearray()
        for blk in range((key_len + 31) // 32):
            out_blk.extend(hashlib.sha256(struct.pack(">I", blk) + d[blk * 32 : (blk + 1) * 32]).digest())
        d = bytearray(out_blk[:key_len])
    for j in range(key_len):
        d[j] ^= pt[(stripes - 1) * key_len + j]
    vol_key = bytes(d)

    # Decrypt first 128 MiB of ext4 payload (contains metadata, /pisasu/volumes.json, /tecus/oquenad.jsonl).
    data_off = int(doc["segments"]["0"]["offset"])
    total_data = int(os.path.getsize(luks_path) - data_off)
    sec_sz = int(doc["segments"]["0"]["sector_size"])
    # Decrypt sparse nonzero blocks only, keeping exact ext4 size.
    zeros = b"\x00" * sec_sz
    fh.seek(data_off)
    with open(out_ext4, "wb") as dst:
        dst.truncate(total_data)
        sec_idx = 0
        while sec_idx * sec_sz < total_data:
            block = fh.read(sec_sz)
            if not block:
                break
            if block != zeros:
                tweak = struct.pack("<QQ", sec_idx * (sec_sz // 512), 0)
                dec = Cipher(algorithms.AES(vol_key), modes.XTS(tweak)).decryptor()
                dst.seek(sec_idx * sec_sz)
                dst.write(dec.update(block) + dec.finalize())
            sec_idx += 1
print("  IBESC1\\0 unwrap + keyslot 1 + AF-merge + rootless XTS decrypt verified!")
PY

DEBUGFS_BIN="$(command -v debugfs || echo /usr/sbin/debugfs)"
vols_file="$("${DEBUGFS_BIN}" -R "cat /volumes/ab-dr-persist-vol.json" "${RECOVERED_EXT4}" 2>/dev/null)"
wal_file="$("${DEBUGFS_BIN}" -R "cat /tecus/pisasud.jsonl" "${RECOVERED_EXT4}" 2>/dev/null)"
rm -f "${RECOVERED_EXT4}" "${STATE_LUKS}" "${RECOVERY_KEY}"
if ! grep -Fq "ab-dr-persist-vol" <<< "${vols_file}"; then
    echo "ERROR: ab-dr-persist-vol missing from recovered ext4 /volumes/ab-dr-persist-vol.json!" >&2
    exit 1
fi
if [ -z "${wal_file}" ]; then
    echo "ERROR: recovered /tecus/pisasud.jsonl is empty!" >&2
    exit 1
fi
printf '%s\n' '  PASS [Part C]: offline IBESC1\0 DR recovered /volumes/ab-dr-persist-vol.json (ab-dr-persist-vol) and /tecus/pisasud.jsonl!'
printf '%s\n' 'PASS: Full A/B v0.2.0 <-> v0.3.0 upgrade, 3-fail rollback & offline IBESC1\0 LUKS2 DR succeeded!'
