#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end v0.2.0 substrate verification for fike/monangar#6:
#   1. Hardened Linux 6.12 kernel (pstore, watchdog, EDAC, DMI sysfs, LUKS2/TPM crypto)
#   2. Static-pie musl ntpd-rs (NTS) packaged in zero-shell EROFS
#   3. Read-only Day-0 companion seed on ESP + SMBIOS OEM injection + i6300esb watchdog
#   4. Live systemd-boot 3-fail Slot B -> Slot A automatic rollback under OVMF Secure Boot + swtpm
#   5. Rootless LUKS2 GPT partition 6 formatting and header verification
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_V020_HOST_PORT:-19443}"
BOOT_TIMEOUT_SECS="${IBITUS_V020_TIMEOUT:-60}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"

OUT_DIR="${REPO_ROOT}/out/v020-substrate"
CACHE_DIR="${REPO_ROOT}/cache"
PKI_DIR="${OUT_DIR}/pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
STATE_SEED_DIR="${OUT_DIR}/state-seed"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_LOG="${OUT_DIR}/substrate-serial.log"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
DISK_IMG="${OUT_DIR}/ibitus-disk.img"
LUKS_DISK_IMG="${OUT_DIR}/luks-check/ibitus-disk.img"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Verifies the v0.2.0 monangar#6 substrate end-to-end in QEMU/KVM + OVMF Secure Boot + swtpm.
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
    echo "[dry-run] Would ensure hardened Linux ${KERNEL_VERSION} kernel (scripts/build-kernel.sh) and static musl ntpd-rs (scripts/build-ntpd-rs.sh)"
    echo "[dry-run] Would stage zero-shell rootfs with ipisd, oquenad, ntp-daemon, ntp-ctl and build EROFS + dm-verity"
    echo "[dry-run] Would build 8 GiB GPT A/B disk with --day0-seed and --slot-b-tries 3, corrupt 1 byte in root-b, and boot QEMU/KVM (--allow-reboot --smbios-seed --watchdog)"
    echo "[dry-run] Would verify systemd-boot 3-fail rollback to Slot A (ibitus-slot-b+0-3.efi), Day-0 seed on ESP, and rootless LUKS2 GPT partition 6 formatting"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 sfdisk mdir cryptsetup; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
SNAKEOIL_TMP_KEY=""
LUKS_KEYFILE=""
stop_pid_file() {
    local pid_file="$1"
    if [ -f "${pid_file}" ]; then
        local pid
        pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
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
    stop_pid_file "${TPM_STATE}/swtpm.pid"
    if [ -n "${SNAKEOIL_TMP_KEY}" ] && [ -f "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
    if [ -n "${LUKS_KEYFILE}" ] && [ -f "${LUKS_KEYFILE}" ]; then
        rm -f "${LUKS_KEYFILE}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> Step 1/5: Ensuring hardened Linux ${KERNEL_VERSION} kernel and static musl ntpd-rs are built"
"${SCRIPT_DIR}/build-kernel.sh" --out "${KERNEL_IMG}"
"${SCRIPT_DIR}/build-ntpd-rs.sh" --cache-dir "${CACHE_DIR}" --out-dir "${NTPD_OUT_DIR}"
"${NTPD_OUT_DIR}/ntp-daemon" --version >/dev/null
"${NTPD_OUT_DIR}/ntp-ctl" --version >/dev/null

echo "==> Step 2/5: Compiling static-pie ipisd/oquenad and host ibctl"
(
    cd "${IBITUS_OS_DIR}"
    env \
        CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=musl-gcc \
        CC_x86_64_unknown_linux_musl=musl-gcc \
        RUSTFLAGS="-C target-feature=+crt-static -C relocation-model=pie" \
        cargo build --release --locked --target x86_64-unknown-linux-musl -p ipisd -p oquenad
    cargo build --release --locked -p ibctl
)
MUSL_DIR="${IBITUS_OS_DIR}/target/x86_64-unknown-linux-musl/release"
IBCTL_BIN="${IBITUS_OS_DIR}/target/release/ibctl"

echo "==> Step 3/5: Generating ephemeral mTLS PKI, Day-0 seed, zero-shell EROFS, and Slot-B-tries=3 disk"
rm -rf "${OUT_DIR}"
mkdir -p "${PKI_DIR}" "${ROOTFS_DIR}/usr/libexec/ibitus" "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/var/lib/ibitus" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/run" "${ROOTFS_DIR}/tmp" \
    "${STATE_SEED_DIR}/oquenad" "${OUT_DIR}/luks-check"
chmod 700 "${PKI_DIR}"

openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/ca.key"
openssl req -x509 -new -key "${PKI_DIR}/ca.key" -sha256 -days 2 \
    -subj "/CN=ibitus-v020-test-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "${PKI_DIR}/ca.pem" >/dev/null 2>&1

sign_leaf() {
    local name="$1"
    local subj="$2"
    local eku="$3"
    local san_ext="$4"
    openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/${name}.key"
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "${subj}" -out "${PKI_DIR}/${name}.csr" >/dev/null 2>&1
    printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=%s\nsubjectAltName=%s\n' "${eku}" "${san_ext}" > "${PKI_DIR}/${name}.ext"
    openssl x509 -req -in "${PKI_DIR}/${name}.csr" -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" \
        -CAcreateserial -days 2 -sha256 -extfile "${PKI_DIR}/${name}.ext" \
        -out "${PKI_DIR}/${name}.pem" >/dev/null 2>&1
    chmod 0600 "${PKI_DIR}/${name}.key"
}

sign_leaf "server" "/CN=oquenad.ibitus.internal" "serverAuth" "URI:spiffe://ibitus.internal/system/oquenad,DNS:localhost,IP:127.0.0.1"
sign_leaf "operator" "/CN=op.ibitus.internal" "clientAuth" "URI:spiffe://ibitus.internal/role/operator/v020-test"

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

install -m 0755 "${MUSL_DIR}/ipisd" "${ROOTFS_DIR}/usr/libexec/ibitus/ipisd"
install -m 0755 "${MUSL_DIR}/oquenad" "${ROOTFS_DIR}/usr/libexec/ibitus/oquenad"
install -m 0755 "${NTPD_OUT_DIR}/ntp-daemon" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-daemon"
install -m 0755 "${NTPD_OUT_DIR}/ntp-ctl" "${ROOTFS_DIR}/usr/libexec/ibitus/ntp-ctl"
install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
chmod 0700 "${STATE_SEED_DIR}/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${STATE_SEED_DIR}/oquenad/server.key"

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

cat > "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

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
ready_path = "/run/ibitus/ntp-daemon/observe"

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
    "--node-id", "ibitus-v020-vm",
    "--trust-domain", "ibitus.internal",
    "--require-pq", "true",
]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
uid = 1001
gid = 1001
supplementary_gids = [1000, 1010]
capabilities = []
EOF
chmod 0644 "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml"

DAY0_SEED="${OUT_DIR}/day0-seed.json"
DAY0_KEY="${PKI_DIR}/day0-signer.key"
DAY0_SIGNERS="${ROOTFS_DIR}/usr/lib/ibitus/certs/day0-signers.json"
openssl genpkey -algorithm ED25519 -out "${DAY0_KEY}"
chmod 0600 "${DAY0_KEY}"
python3 - "${DAY0_KEY}" "${DAY0_SIGNERS}" "${DAY0_SEED}" <<'PY'
import base64, json, subprocess, sys, tempfile, time

key_path, signers_path, seed_path = sys.argv[1:4]
spki_der = subprocess.check_output(
    ["openssl", "pkey", "-in", key_path, "-pubout", "-outform", "DER"]
)
pub_raw = spki_der[-32:]
if len(pub_raw) != 32:
    raise SystemExit(f"expected 32-byte raw Ed25519 pubkey, got {len(pub_raw)}")
pub_b64 = base64.b64encode(pub_raw).decode("ascii")

key_id = "v020-day0-k1"
with open(signers_path, "w", encoding="utf-8") as fh:
    json.dump({"signers": {key_id: pub_b64}}, fh)

now_ms = int(time.time() * 1000)
payload = {
    "node_id": "ibitus-v020-vm",
    "trust_domain": "ibitus.internal",
    "issued_unix_ms": now_ms - 1000,
    "expires_unix_ms": now_ms + 3_600_000,
    "network": None,
    "nts_servers": [],
    "operator_bindings": [],
}
canonical = b"ibitus-day0-seed-v1\0" + json.dumps(payload, separators=(",", ":")).encode("utf-8")
with tempfile.NamedTemporaryFile(delete=False) as tf:
    tf.write(canonical)
    msg_path = tf.name
sig_raw = subprocess.check_output(
    ["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key_path, "-in", msg_path]
)
import os
os.unlink(msg_path)
if len(sig_raw) != 64:
    raise SystemExit(f"expected 64-byte Ed25519 signature, got {len(sig_raw)}")

envelope = {
    "schema_version": 1,
    "key_id": key_id,
    "signature_b64": base64.b64encode(sig_raw).decode("ascii"),
    "payload": payload,
}
with open(seed_path, "w", encoding="utf-8") as fh:
    json.dump(envelope, fh)
PY
chmod 0644 "${DAY0_SIGNERS}" "${DAY0_SEED}"
chmod -R go-w "${ROOTFS_DIR}"

"${MUSL_DIR}/ipisd" --manifest "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" --dry-run
"${SCRIPT_DIR}/build-erofs-verity.sh" --allow-minimal-rootfs --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"

"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${STATE_SEED_DIR}" \
    --day0-seed "${DAY0_SEED}" \
    --slot-b-tries 3 \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 loglevel=6 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-v020:eth0:off" \
    --out-dir "${OUT_DIR}"

# Corrupt 1 byte in root-b (leaving root-a healthy) so Slot B fails dm-verity 3 times.
python3 - "${DISK_IMG}" <<'PY'
import json, subprocess, sys

disk = sys.argv[1]
data = json.loads(subprocess.check_output(["sfdisk", "--json", disk], text=True))
root_b = next(p for p in data["partitiontable"]["partitions"] if p.get("name") == "root-b")
offset = int(root_b["start"]) * 512 + 4096
with open(disk, "r+b") as f:
    f.seek(offset)
    orig = f.read(1)
    f.seek(offset)
    f.write(bytes([orig[0] ^ 0xFF]))
print(f"Corrupted 1 byte in root-b at offset {offset} (root-a left intact)")
PY

echo "==> Step 4/5: Booting QEMU/KVM (--allow-reboot --smbios-seed --watchdog) and verifying 3-fail fallback to Slot A"
rm -rf "${TPM_STATE}" "${SERIAL_LOG}"
t0="$(python3 -c 'import time; print(f"{time.monotonic():.6f}")')"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --reset-vars \
    --allow-reboot \
    --smbios-seed "${DAY0_SEED}" \
    --watchdog \
    --disk "${DISK_IMG}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${TPM_STATE}" \
    >"${SERIAL_LOG}" 2>&1 &
QEMU_PID=$!

ENDPOINT="https://127.0.0.1:${HOST_PORT}"
deadline="$(python3 -c 'import sys; print(float(sys.argv[1]) + float(sys.argv[2]))' "${t0}" "${BOOT_TIMEOUT_SECS}")"
node_info_json=""
while true; do
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited unexpectedly before Slot A fallback reached API. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    if node_info_json="$("${IBCTL_BIN}" \
        --endpoint "${ENDPOINT}" \
        --server-name localhost \
        --ca-cert "${PKI_DIR}/ca.pem" \
        --client-cert "${PKI_DIR}/operator.pem" \
        --client-key "${PKI_DIR}/operator.key" \
        --timeout-secs 1 \
        --output json node info 2>/dev/null)"; then
        t_fallback="$(python3 -c 'import sys, time; print(f"{time.monotonic() - float(sys.argv[1]):.3f}")' "${t0}")"
        break
    fi
    if python3 -c 'import sys, time; sys.exit(0 if time.monotonic() < float(sys.argv[1]) else 1)' "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: Timed out waiting for Slot A fallback after ${BOOT_TIMEOUT_SECS}s. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done

cotes_json=""
for _ in $(seq 1 50); do
    cotes_json="$("${IBCTL_BIN}" \
        --endpoint "${ENDPOINT}" \
        --server-name localhost \
        --ca-cert "${PKI_DIR}/ca.pem" \
        --client-cert "${PKI_DIR}/operator.pem" \
        --client-key "${PKI_DIR}/operator.key" \
        --output json node system-cotes 2>/dev/null || true)"
    if python3 - "${cotes_json}" <<'PY' 2>/dev/null
import json, sys
rows = json.loads(sys.argv[1])
by_name = {r["name"]: r for r in rows}
assert "oquenad" in by_name and by_name["oquenad"]["running"] and by_name["oquenad"]["pid"] > 1
assert "ntp-daemon" in by_name and by_name["ntp-daemon"]["running"] and by_name["ntp-daemon"]["pid"] > 1
PY
    then
        break
    fi
    sleep 0.2
done
python3 - "${cotes_json}" <<'PY'
import json, sys
rows = json.loads(sys.argv[1])
by_name = {r["name"]: r for r in rows}
assert "oquenad" in by_name and by_name["oquenad"]["running"] and by_name["oquenad"]["pid"] > 1, rows
assert "ntp-daemon" in by_name and by_name["ntp-daemon"]["running"] and by_name["ntp-daemon"]["pid"] > 1, rows
PY

kill "${QEMU_PID}" 2>/dev/null || true
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_pid_file "${TPM_STATE}/swtpm.pid"

# Inspect ESP via mdir to prove systemd-boot decremented Slot B tries from +3 to +0-3 and kept day0-seed.json.
ESP_IMG="${OUT_DIR}/esp-inspect.img"
python3 - "${DISK_IMG}" "${ESP_IMG}" <<'PY'
import json, subprocess, sys

disk, esp_out = sys.argv[1], sys.argv[2]
data = json.loads(subprocess.check_output(["sfdisk", "--json", disk], text=True))
esp = next(p for p in data["partitiontable"]["partitions"] if p.get("name") == "ESP")
start_off = int(esp["start"]) * 512
size_bytes = int(esp["size"]) * 512
with open(disk, "rb") as src, open(esp_out, "wb") as dst:
    src.seek(start_off)
    rem = size_bytes
    while rem > 0:
        chunk = src.read(min(rem, 4 * 1024 * 1024))
        if not chunk:
            break
        dst.write(chunk)
        rem -= len(chunk)
PY

esp_linux="$(mdir -i "${ESP_IMG}" ::/EFI/Linux)"
esp_ibitus="$(mdir -i "${ESP_IMG}" ::/EFI/ibitus)"
rm -f "${ESP_IMG}"

if ! grep -qi "ibitus-slot-b+0-3.efi" <<< "${esp_linux}"; then
    echo "ERROR: expected systemd-boot to decrement Slot B to ibitus-slot-b+0-3.efi, found:" >&2
    printf '%s\n' "${esp_linux}" >&2
    exit 1
fi
if ! grep -qi "day0-seed.json" <<< "${esp_ibitus}"; then
    echo "ERROR: Day-0 companion seed missing from ESP:/EFI/ibitus" >&2
    printf '%s\n' "${esp_ibitus}" >&2
    exit 1
fi

reboots="$(grep -c "BdsDxe: starting Boot" "${SERIAL_LOG}" || true)"
verity_errors="$(grep -ci "dm-verity\|verity.*corrupt\|I/O error" "${SERIAL_LOG}" || true)"
if [ "${reboots}" -lt 4 ]; then
    echo "ERROR: expected >= 4 UEFI boot attempts (3 failed Slot B + 1 healthy Slot A), saw ${reboots}" >&2
    exit 1
fi
if [ "${verity_errors}" -lt 3 ]; then
    echo "ERROR: expected >= 3 dm-verity corruption errors on Slot B, saw ${verity_errors}" >&2
    exit 1
fi
if grep -Fq "day-0 seed rejected" "${SERIAL_LOG}"; then
    echo "ERROR: guest rejected signed Day-0 seed:" >&2
    grep -F "day-0 seed rejected" "${SERIAL_LOG}" >&2
    exit 1
fi
if ! grep -Fq "ipisd: day-0 seed verified (key_id=v020-day0-k1, trust_domain=ibitus.internal)" "${SERIAL_LOG}"; then
    echo "ERROR: guest serial log missing signed Day-0 verification confirmation" >&2
    cat "${SERIAL_LOG}" >&2
    exit 1
fi

echo "==> Step 5/5: Verifying rootless LUKS2 state partition formatting (--luks-keyfile)"
LUKS_KEYFILE="$(mktemp)"
chmod 600 "${LUKS_KEYFILE}"
openssl rand -out "${LUKS_KEYFILE}" 32
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --luks-keyfile "${LUKS_KEYFILE}" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --out-dir "${OUT_DIR}/luks-check"

python3 - "${LUKS_DISK_IMG}" <<'PY'
import json, re, subprocess, sys, tempfile

disk = sys.argv[1]
data = json.loads(subprocess.check_output(["sfdisk", "--json", disk], text=True))
state = next(p for p in data["partitiontable"]["partitions"] if p.get("name") == "state")
offset = int(state["start"]) * 512
with open(disk, "rb") as fh:
    fh.seek(offset)
    hdr = fh.read(32 * 1024 * 1024)
with tempfile.NamedTemporaryFile(suffix=".luks2") as tf:
    tf.write(hdr)
    tf.flush()
    dump = subprocess.check_output(["cryptsetup", "luksDump", tf.name], text=True)
    if not re.search(r"^Version:\s+2\b", dump, re.MULTILINE):
        raise SystemExit(f"ERROR: LUKS2 dump missing Version 2:\n{dump}")
    for needle in ("aes-xts-plain64", "66666666-7777-4888-8999-aaaaaaaaaaaa"):
        if needle not in dump:
            raise SystemExit(f"ERROR: LUKS2 dump missing {needle!r}:\n{dump}")
print("PASS [LUKS2 partition 6]: verified Version 2, aes-xts-plain64, UUID 66666666-7777-4888-8999-aaaaaaaaaaaa")
PY

KERNEL_VERSION="${KERNEL_VERSION}" python3 - "${node_info_json}" "${t_fallback}" "${reboots}" "${verity_errors}" <<'PY'
import json, os, sys

info = json.loads(sys.argv[1])
t_fb, boots, verrs = float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
expected_kernel = os.environ["KERNEL_VERSION"]
assert info["secure_boot_enabled"] is True, info
assert info["tpm_ready"] is True, info
assert info["kernel_release"] == expected_kernel, f"expected={expected_kernel}, got={info}"
print(
    f"PASS [v0.2.0 substrate E2E]: uefi_attempts={boots} (>=4), slot_b_exhausted=ibitus-slot-b+0-3.efi, "
    f"fallback_to_slot_a_api={t_fb:.3f}s, verity_errors_logged={verrs} (>=3), "
    f"day0_verified=v020-day0-k1, ntp_daemon=running, "
    f"secure_boot={info['secure_boot_enabled']}, tpm_ready={info['tpm_ready']}, kernel={info['kernel_release']}"
)
PY
echo "PASS: Full v0.2.0 monangar#6 substrate verification succeeded!"
