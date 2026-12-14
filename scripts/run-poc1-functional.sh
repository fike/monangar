#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end PoC-1 functional test: builds Linux 6.12 KSPP kernel + static musl binaries +
# EROFS + dm-verity + signed UKI + GPT A/B disk, boots in QEMU/KVM + OVMF + swtpm,
# and verifies ibctl <-> oquenad PQ-mTLS + Cedar authorization + PoC-1 gates.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-$(cd "${REPO_ROOT}/../ibitus-os" && pwd)}"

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
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Executes the full real-VM PoC-1 functional verification pipeline.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --host-port)
            HOST_PORT="$2"
            shift 2
            ;;
        --timeout)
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
    echo "[dry-run] Would build Linux ${KERNEL_VERSION} KSPP kernel via scripts/build-kernel.sh"
    echo "[dry-run] Would cross-compile static ipisd & oquenad (x86_64-unknown-linux-musl) and host ibctl in ${IBITUS_OS_DIR}"
    echo "[dry-run] Would generate ephemeral PoC-1 PKI + stage zero-shell rootfs + run build-erofs-verity.sh & build-uki-disk.sh"
    echo "[dry-run] Would boot QEMU/KVM + OVMF + swtpm TPM 2.0 on port ${HOST_PORT} and verify all PoC-1 mTLS/Cedar/RSS/boot gates"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo musl-gcc openssl file python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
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

echo "==> Step 3/6: Generating ephemeral PoC-1 mTLS PKI and UEFI signing cert"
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

openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 7 \
    -keyout "${PKI_DIR}/uefi-dev.key" \
    -out "${PKI_DIR}/uefi-dev.crt" \
    -subj "/CN=IbitusOS PoC-1 UEFI Ephemeral Signer" 2>/dev/null

echo "==> Step 4/6: Staging zero-shell rootfs and building EROFS + dm-verity + signed UKI disk"
rm -rf "${ROOTFS_DIR}"
mkdir -p \
    "${ROOTFS_DIR}/usr/libexec/ibitus" \
    "${ROOTFS_DIR}/usr/lib/ibitus/certs" \
    "${ROOTFS_DIR}/etc/ibitus" \
    "${ROOTFS_DIR}/proc" \
    "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/run" \
    "${ROOTFS_DIR}/etc" \
    "${ROOTFS_DIR}/tmp" \
    "${ROOTFS_DIR}/var"

install -m 0755 "${IPISD_BIN}" "${ROOTFS_DIR}/usr/libexec/ibitus/ipisd"
install -m 0755 "${OQUENAD_BIN}" "${ROOTFS_DIR}/usr/libexec/ibitus/oquenad"
install -m 0644 "${PKI_DIR}/ca.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/ca.pem"
install -m 0644 "${PKI_DIR}/server.pem" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.pem"
install -m 0600 "${PKI_DIR}/server.key" "${ROOTFS_DIR}/usr/lib/ibitus/certs/server.key"

cat > "${ROOTFS_DIR}/etc/ibitus/system-cotes.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

[[cotes]]
name = "oquenad"
exec_path = "/usr/libexec/ibitus/oquenad"
args = [
    "--listen", "0.0.0.0:7443",
    "--uds", "/run/ibitus/oquenad.sock",
    "--ca-cert", "/usr/lib/ibitus/certs/ca.pem",
    "--server-cert", "/usr/lib/ibitus/certs/server.pem",
    "--server-key", "/usr/lib/ibitus/certs/server.key",
    "--wal-path", "/run/ibitus/tecus/oquenad.jsonl",
    "--node-id", "ibitus-poc1-vm",
    "--trust-domain", "ibitus.internal",
]
memory_max_bytes = 134217728
pids_max = 128
restart_on_failure = true
EOF

"${IPISD_BIN}" --manifest "${ROOTFS_DIR}/etc/ibitus/system-cotes.toml" --dry-run

"${SCRIPT_DIR}/build-erofs-verity.sh" --rootfs-dir "${ROOTFS_DIR}" --out-dir "${OUT_DIR}"
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${PKI_DIR}/uefi-dev.key" \
    --uefi-cert "${PKI_DIR}/uefi-dev.crt" \
    --out-dir "${OUT_DIR}"

echo "==> Step 5/6: Booting IbitusOS in QEMU/KVM + OVMF + swtpm TPM 2.0 (serial -> ${SERIAL_LOG})"
rm -rf "${TPM_STATE}" "${SERIAL_LOG}"
t0="$(python3 -c 'import time; print(f"{time.monotonic():.6f}")')"

"${SCRIPT_DIR}/run-qemu-poc1.sh" \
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

deadline="$(python3 -c "print(${t0} + ${BOOT_TIMEOUT_SECS})")"
node_info_json=""
while true; do
    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited unexpectedly before API became ready. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi

    if node_info_json="$(run_ibctl_op --output json node info 2>/dev/null)"; then
        t_boot="$(python3 -c "import time; print(f'{time.monotonic() - ${t0}:.3f}')")"
        break
    fi

    if python3 -c "import time, sys; sys.exit(0 if time.monotonic() < ${deadline} else 1)"; then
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
    f"dm_verity_enforced={health['dm_verity_enforced']}, "
    f"ipisd_rss={rss / (1024 * 1024):.2f} MiB (<8 MiB), "
    f"oquenad_pid={oquenad_rows[0]['pid']}, saga_id={confirm['saga_id']}"
)
PY

# Flush brief serial output then verify expected PID 1 + oquenad console lines and zero panics.
sleep 0.2
for marker in \
    "ipisd: mounts ready" \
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

echo "PASS [PoC-1 negative authz]: untrusted SPIFFE ID denied -> ${untrusted_err}"
echo "PASS [PoC-1 serial log]: clean PID 1 + oquenad boot with zero kernel panics."
echo "PASS: Full PoC-1 end-to-end functional test succeeded!"
