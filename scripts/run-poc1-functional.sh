#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end PoC-1 functional test: builds Linux 6.12 KSPP kernel + static musl binaries +
# EROFS + dm-verity + signed UKI + GPT A/B disk, boots in QEMU/KVM + OVMF Secure Boot + swtpm,
# and verifies ibctl <-> oquenad PQ-mTLS + Cedar authorization + Secure Boot + negative verity fail-closed.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_QEMU_HOST_PORT:-17443}"
BOOT_TIMEOUT_SECS="${IBITUS_POC1_TIMEOUT:-30}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"

OUT_DIR="${REPO_ROOT}/out"
CACHE_DIR="${REPO_ROOT}/cache"
PKI_DIR="${OUT_DIR}/poc1-pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
SERIAL_LOG="${OUT_DIR}/poc1-serial.log"
CORRUPT_DISK="${OUT_DIR}/ibitus-disk-corrupt.img"
CORRUPT_TPM_STATE="${OUT_DIR}/tmp-swtpm-corrupt"
CORRUPT_SERIAL_LOG="${OUT_DIR}/poc1-corrupt-serial.log"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Executes the full real-VM PoC-1 functional verification pipeline (including UEFI Secure Boot
and negative dm-verity block-corruption fail-closed E2E).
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
    echo "[dry-run] Would build Linux ${KERNEL_VERSION} KSPP kernel via scripts/build-kernel.sh"
    echo "[dry-run] Would cross-compile static ipisd & oquenad (x86_64-unknown-linux-musl) and host ibctl in ${IBITUS_OS_DIR}"
    echo "[dry-run] Would generate ephemeral PoC-1 PKI + Secure Boot UKI + stage zero-shell rootfs + run build-erofs-verity.sh & build-uki-disk.sh"
    echo "[dry-run] Would boot QEMU/KVM + OVMF Secure Boot + swtpm TPM 2.0 on port ${HOST_PORT}, verify PoC-1 gates + secure_boot_enabled=True, and verify corrupted dm-verity fails closed"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3 sfdisk; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
CORRUPT_QEMU_PID=""
SNAKEOIL_TMP_KEY=""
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
cleanup() {
    set +e
    for p in "${QEMU_PID}" "${CORRUPT_QEMU_PID}"; do
        if [ -n "${p}" ] && kill -0 "${p}" 2>/dev/null; then
            kill "${p}" 2>/dev/null || true
            wait "${p}" 2>/dev/null || true
        fi
    done
    stop_pid_file "${TPM_STATE}/swtpm.pid"
    stop_pid_file "${CORRUPT_TPM_STATE}/swtpm.pid"
    if [ -n "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
    rm -rf "${CORRUPT_DISK}" "${CORRUPT_TPM_STATE}"
}
trap cleanup EXIT

echo "==> Step 1/6: Ensuring hardened Linux ${KERNEL_VERSION} kernel is built"
"${SCRIPT_DIR}/build-kernel.sh" --out "${KERNEL_IMG}"

echo "==> Step 2/6: Compiling static-pie musl daemons (ipisd, oquenad) and host ibctl"
(
    cd "${IBITUS_OS_DIR}"
    CC_x86_64_unknown_linux_musl=musl-gcc \
        cargo build --release --locked --target x86_64-unknown-linux-musl -p ipisd -p oquenad
    cargo build --release --locked -p ibctl
)

IPISD_BIN="${IBITUS_OS_DIR}/target/x86_64-unknown-linux-musl/release/ipisd"
OQUENAD_BIN="${IBITUS_OS_DIR}/target/x86_64-unknown-linux-musl/release/oquenad"
IBCTL_BIN="${IBITUS_OS_DIR}/target/release/ibctl"

for static_bin in "${IPISD_BIN}" "${OQUENAD_BIN}"; do
    info_line="$(file -b "${static_bin}")"
    echo "  binary: ${static_bin} -> ${info_line}"
    if [[ "${info_line}" != *"static"* ]]; then
        echo "ERROR: expected static ELF for ${static_bin}, got: ${info_line}" >&2
        exit 1
    fi
done

echo "==> Step 3/6: Generating ephemeral PoC-1 mTLS PKI and loading UEFI Secure Boot signer"
rm -rf "${PKI_DIR}"
mkdir -p "${PKI_DIR}"
chmod 700 "${PKI_DIR}"

cat > "${PKI_DIR}/ca.ext" <<'EOF'
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOF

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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/poc1
EOF

cat > "${PKI_DIR}/untrusted.ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectAltName = URI:spiffe://ibitus.internal/workload/untrusted
EOF

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS PoC-1 Ephemeral Root CA" \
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
sign_leaf "operator" "/CN=operator-poc1.ibitus.internal"
sign_leaf "untrusted" "/CN=untrusted-workload.ibitus.internal"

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

echo "==> Step 4/6: Staging zero-shell rootfs and building EROFS + dm-verity + signed UKI disk"
rm -rf "${ROOTFS_DIR}" "${OUT_DIR}/poc1-state-seed"
mkdir -p \
    "${ROOTFS_DIR}/usr/libexec/ibitus" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/var/lib/ibitus" \
    "${ROOTFS_DIR}/proc" \
    "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/run" \
    "${ROOTFS_DIR}/tmp" \
    "${OUT_DIR}/poc1-state-seed/oquenad"

install -m 0755 "${IPISD_BIN}" "${ROOTFS_DIR}/usr/libexec/ibitus/ipisd"
install -m 0755 "${OQUENAD_BIN}" "${ROOTFS_DIR}/usr/libexec/ibitus/oquenad"
install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
# Private keys never enter immutable EROFS; seed exclusively onto ext4 state partition.
chmod 0700 "${OUT_DIR}/poc1-state-seed/oquenad"
install -m 0600 "${PKI_DIR}/server.key" "${OUT_DIR}/poc1-state-seed/oquenad/server.key"

cat > "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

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
    "--node-id", "ibitus-poc1-vm",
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
chmod -R go-w "${ROOTFS_DIR}"

"${IPISD_BIN}" --manifest "${ROOTFS_DIR}/usr/lib/ibitus/system-cotes.toml" --dry-run

"${SCRIPT_DIR}/build-erofs-verity.sh" --allow-minimal-rootfs --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --format-state \
    --state-seed-dir "${OUT_DIR}/poc1-state-seed" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --out-dir "${OUT_DIR}"

echo "==> Step 5/6: Booting IbitusOS in QEMU/KVM + OVMF Secure Boot + swtpm TPM 2.0 (serial -> ${SERIAL_LOG})"
rm -rf "${TPM_STATE}" "${SERIAL_LOG}"
t0="$(python3 -c 'import time; print(f"{time.monotonic():.6f}")')"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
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

deadline="$(python3 -c 'import sys; print(float(sys.argv[1]) + float(sys.argv[2]))' "${t0}" "${BOOT_TIMEOUT_SECS}")"
node_info_json=""
while true; do
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited unexpectedly before API became ready. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi

    if node_info_json="$(run_ibctl_op --timeout-secs 1 --output json node info 2>/dev/null)"; then
        t_boot="$(python3 -c 'import sys, time; print(f"{time.monotonic() - float(sys.argv[1]):.3f}")' "${t0}")"
        break
    fi

    if python3 -c 'import sys, time; sys.exit(0 if time.monotonic() < float(sys.argv[1]) else 1)' "${deadline}"; then
        sleep 0.2
    else
        echo "ERROR: Timed out after ${BOOT_TIMEOUT_SECS}s waiting for oquenad mTLS endpoint. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done

echo "==> Step 6/6: Executing end-to-end PoC-1 assertions (API ready in ${t_boot}s)"
node_health_json="$(run_ibctl_op --output json node health)"
system_cotes_json="$(run_ibctl_op --output json node system-cotes)"
pisasu_before_json="$(run_ibctl_op --output json pisasu status)"
confirm_boot_json="$(run_ibctl_op --output json pisasu confirm-boot --notes "poc1-qemu-e2e")"
pisasu_after_json="$(run_ibctl_op --output json pisasu status)"

# Verify Cedar default-deny rejects an untrusted workload SPIFFE identity over valid mTLS.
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
set -e
if [ "${untrusted_rc}" -eq 0 ]; then
    echo "ERROR: untrusted SPIFFE identity unexpectedly passed Cedar authorization" >&2
    exit 1
fi
if ! grep -iqE 'permission|denied|cedar' <<< "${untrusted_err}"; then
    echo "ERROR: expected Cedar PermissionDenied error for untrusted identity, got: ${untrusted_err}" >&2
    exit 1
fi

export POC1_BOOT_SECS="${t_boot}"
export POC1_NODE_INFO="${node_info_json}"
export POC1_NODE_HEALTH="${node_health_json}"
export POC1_SYSTEM_COTES="${system_cotes_json}"
export POC1_PISASU_BEFORE="${pisasu_before_json}"
export POC1_CONFIRM_BOOT="${confirm_boot_json}"
export POC1_PISASU_AFTER="${pisasu_after_json}"

python3 - <<'PY'
import json, os

boot_secs = float(os.environ["POC1_BOOT_SECS"])
assert boot_secs < 10.0, f"PoC-1 boot gate failed: {boot_secs:.3f}s >= 10.0s"

info = json.loads(os.environ["POC1_NODE_INFO"])
assert info["node_id"] == "ibitus-poc1-vm", info
assert info["kernel_release"].startswith("6.12."), info
assert info["architecture"] == "x86_64", info
assert info["tpm_ready"] is True, info
assert info["secure_boot_enabled"] is True, info

health = json.loads(os.environ["POC1_NODE_HEALTH"])
assert health["dm_verity_enforced"] is True, health
rss = health["ipisd_rss_bytes"]
assert 0 < rss < 8 * 1024 * 1024, f"PoC-1 RSS gate failed: ipisd_rss_bytes={rss}"

cotes = json.loads(os.environ["POC1_SYSTEM_COTES"])
oquenad_rows = [c for c in cotes if c["name"] == "oquenad"]
assert len(oquenad_rows) == 1, cotes
assert oquenad_rows[0]["running"] is True, oquenad_rows
assert oquenad_rows[0]["pid"] > 1, oquenad_rows

before = json.loads(os.environ["POC1_PISASU_BEFORE"])
assert before["boot_confirmed"] is False, before

confirm = json.loads(os.environ["POC1_CONFIRM_BOOT"])
assert confirm["confirmed"] is True, confirm
assert len(confirm["saga_id"]) > 0, confirm

after = json.loads(os.environ["POC1_PISASU_AFTER"])
assert after["boot_confirmed"] is True, after

print(
    f"PASS [PoC-1 JSON gates]: boot={boot_secs:.3f}s (<10s), "
    f"kernel={info['kernel_release']}, tpm_ready={info['tpm_ready']}, "
    f"secure_boot_enabled={info['secure_boot_enabled']}, "
    f"dm_verity_enforced={health['dm_verity_enforced']}, "
    f"ipisd_rss={rss / (1024 * 1024):.2f} MiB (<8 MiB), "
    f"oquenad_pid={oquenad_rows[0]['pid']}, saga_id={confirm['saga_id']}"
)
PY

# Flush brief serial output then verify expected PID 1 + oquenad console lines and zero panics.
sleep 0.2
for marker in \
    "ipisd: mounts ready" \
    "ipisd: efivarfs mounted (ro)" \
    "ipisd: sysctls enforced" \
    "ipisd: cgroup v2 init.scope ready" \
    "ipisd: started 1 System Cotes" \
    "oquenad: ready (node_id=ibitus-poc1-vm, trust_domain=ibitus.internal)"; do
    if ! grep -Fq "${marker}" "${SERIAL_LOG}"; then
        echo "ERROR: missing expected boot marker '${marker}' in ${SERIAL_LOG}" >&2
        cat "${SERIAL_LOG}" >&2
        exit 1
    fi
done
if grep -Fq "Kernel panic" "${SERIAL_LOG}"; then
    echo "ERROR: Kernel panic detected in ${SERIAL_LOG}" >&2
    cat "${SERIAL_LOG}" >&2
    exit 1
fi

# Cleanly stop happy-path QEMU + swtpm before running negative dm-verity corruption test.
if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
fi
QEMU_PID=""
stop_pid_file "${TPM_STATE}/swtpm.pid"

echo "==> Negative E2E: corrupting 1 byte in root-a EROFS block to verify dm-verity restart_on_corruption"
rm -rf "${CORRUPT_DISK}" "${CORRUPT_TPM_STATE}" "${CORRUPT_SERIAL_LOG}"
cp --sparse=always "${OUT_DIR}/ibitus-disk.img" "${CORRUPT_DISK}"

sfdisk --json "${CORRUPT_DISK}" | python3 -c '
import json, sys
disk_path = sys.argv[1]
data = json.load(sys.stdin)
parts = {p["name"]: p for p in data["partitiontable"]["partitions"] if "name" in p}
root_a_start = int(parts["root-a"]["start"])
target_offset = (root_a_start * 512) + 4096
with open(disk_path, "r+b") as fh:
    fh.seek(target_offset)
    orig = fh.read(1)
    assert len(orig) == 1
    fh.seek(target_offset)
    fh.write(bytes([orig[0] ^ 0xFF]))
print(f"Corrupted 1 byte at offset {target_offset} (root-a start sector={root_a_start} + 4096 B)")
' "${CORRUPT_DISK}"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
    --reset-vars \
    --disk "${CORRUPT_DISK}" \
    --host-port "${HOST_PORT}" \
    --tpm-state "${CORRUPT_TPM_STATE}" \
    >"${CORRUPT_SERIAL_LOG}" 2>&1 &
CORRUPT_QEMU_PID=$!

corrupt_deadline="$(python3 -c 'import sys, time; print(time.monotonic() + float(sys.argv[1]))' "${BOOT_TIMEOUT_SECS}")"
while kill -0 "${CORRUPT_QEMU_PID}" 2>/dev/null; do
    if python3 -c 'import sys, time; sys.exit(0 if time.monotonic() < float(sys.argv[1]) else 1)' "${corrupt_deadline}"; then
        sleep 0.2
    else
        echo "ERROR: corrupted dm-verity VM stayed alive past ${BOOT_TIMEOUT_SECS}s instead of failing closed. Serial log:" >&2
        cat "${CORRUPT_SERIAL_LOG}" >&2 || true
        exit 1
    fi
done
wait "${CORRUPT_QEMU_PID}" || true
CORRUPT_QEMU_PID=""
stop_pid_file "${CORRUPT_TPM_STATE}/swtpm.pid"

if grep -Fq "oquenad: ready" "${CORRUPT_SERIAL_LOG}"; then
    echo "ERROR: corrupted dm-verity VM unexpectedly reached oquenad ready state!" >&2
    cat "${CORRUPT_SERIAL_LOG}" >&2
    exit 1
fi
if ! grep -qiE 'verity|corrupt|restart|unable to mount root' "${CORRUPT_SERIAL_LOG}"; then
    echo "ERROR: corrupted dm-verity serial log missing expected failure diagnostic:" >&2
    cat "${CORRUPT_SERIAL_LOG}" >&2
    exit 1
fi
rm -rf "${CORRUPT_DISK}" "${CORRUPT_TPM_STATE}"

echo "PASS [PoC-1 negative authz]: untrusted SPIFFE ID denied -> ${untrusted_err}"
echo "PASS [PoC-1 negative dm-verity]: tampered root-a block aborted/restarted fail-closed without reaching userspace!"
echo "PASS [PoC-1 serial log]: clean PID 1 + efivarfs(ro) + oquenad boot with zero kernel panics."
echo "PASS: Full PoC-1 end-to-end functional test succeeded!"
