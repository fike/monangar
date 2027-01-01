#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# End-to-end live QEMU/KVM unattended bare-metal installer verification:
# builds ibitus-installer.{iso,efi,ipxe}, boots ISO against a blank 8 GiB virtual NVMe disk
# (/dev/nvme0n1), verifies offline GPT A/B + LUKS2 header + ESP artifacts, detaches ISO,
# boots the installed NVMe disk ALONE under OVMF Secure Boot + same swtpm, and verifies
# live IBTPMv3 TPM-unsealed LUKS2 + dm-verity + 7 System Cotes via ibctl (fike/monangar#12 AC 2).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"

DRY_RUN=0
HOST_PORT="${IBITUS_INSTALLER_HOST_PORT:-19743}"
BOOT_TIMEOUT_SECS="${IBITUS_INSTALLER_TIMEOUT:-90}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/OVMF/OVMF_VARS_4M.snakeoil.fd}"

OUT_DIR="${REPO_ROOT}/out/installer-e2e"
CACHE_DIR="${REPO_ROOT}/cache"
NTPD_OUT_DIR="${REPO_ROOT}/out/ntpd-rs"
PKI_DIR="${OUT_DIR}/pki"
ROOTFS_DIR="${OUT_DIR}/rootfs"
STORAGE_UTILS_DIR="${OUT_DIR}/storage-utils"
MEDIA_DIR="${OUT_DIR}/media"
TPM_STATE="${OUT_DIR}/tmp-swtpm"
KERNEL_IMG="${CACHE_DIR}/vmlinuz-${KERNEL_VERSION}-ibitus"
NVME_IMG="${OUT_DIR}/blank-nvme.img"
SERIAL_1="${OUT_DIR}/boot1-install.log"
SERIAL_2="${OUT_DIR}/boot2-nvme.log"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--host-port PORT] [--timeout SECS]

Deploys IbitusOS unattended from ibitus-installer.iso onto a blank 8 GiB virtual NVMe disk
in QEMU/KVM + OVMF Secure Boot + swtpm, then boots the installed NVMe disk standalone.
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
    echo "[dry-run] Would build kernel, ntpd-rs, 7-Cotis musl rootfs + ibitus-install + ibitus-partprobe + host ibctl/ibitus-cryptsetup"
    echo "[dry-run] Would invoke build-installer-media.sh -> ibitus-installer.{iso,efi,ipxe} + SHA256SUMS"
    echo "[dry-run] Would boot ISO against blank 8 GiB virtual NVMe (/dev/nvme0n1), verify COMPLETE + GPT A/B + LUKS2 + ESP"
    echo "[dry-run] Would detach ISO and boot installed NVMe disk alone verifying IBTPMv3 LUKS2 unseal + dm-verity + 7 Cotes"
    exit 0
fi

if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi
for req in cargo musl-gcc openssl python3 sfdisk mkfs.ext4 mdir swtpm cryptsetup qemu-system-x86_64; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

QEMU_PID=""
SWTPM_PID=""
SNAKEOIL_TMP_KEY=""
stop_swtpm() {
    if [ -n "${SWTPM_PID}" ] && kill -0 "${SWTPM_PID}" 2>/dev/null; then
        kill "${SWTPM_PID}" 2>/dev/null || true
        for _ in $(seq 1 40); do
            kill -0 "${SWTPM_PID}" 2>/dev/null || break
            sleep 0.05
        done
        kill -9 "${SWTPM_PID}" 2>/dev/null || true
    fi
    SWTPM_PID=""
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
}
trap cleanup EXIT INT TERM

start_swtpm() {
    stop_swtpm
    rm -f "${TPM_STATE}/swtpm-sock" "${TPM_STATE}/swtpm.pid"
    swtpm socket --tpm2 \
        --tpmstate "dir=${TPM_STATE}" \
        --ctrl "type=unixio,path=${TPM_STATE}/swtpm-sock,terminate" \
        --pid "file=${TPM_STATE}/swtpm.pid" \
        --daemon
    for _ in $(seq 1 100); do
        [ -S "${TPM_STATE}/swtpm-sock" ] && break
        sleep 0.05
    done
    SWTPM_PID="$(cat "${TPM_STATE}/swtpm.pid" 2>/dev/null || true)"
}

echo "==> Step 1/5: Building kernel, ntpd-rs, static-pie daemons, ibitus-install, and storage-utils"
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
    "${OUT_DIR}/state-seed-input/oquenad" "${OUT_DIR}/slot-work" "${MEDIA_DIR}" "${TPM_STATE}"
chmod 700 "${PKI_DIR}"

echo "==> Step 2/5: Staging NVMe-targeted 7-Cotis rootfs, UKIs, signed pcr-policy, and installer media"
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
subjectAltName = URI:spiffe://ibitus.internal/role/operator/installer-e2e
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/ca.key" 2>/dev/null
openssl req -new -x509 -sha256 -days 7 -key "${PKI_DIR}/ca.key" \
    -subj "/CN=IbitusOS Installer E2E Root CA" -out "${PKI_DIR}/ca.pem" \
    -addext "basicConstraints = critical, CA:TRUE" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
for name in server operator; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${PKI_DIR}/${name}.key" 2>/dev/null
    openssl req -new -key "${PKI_DIR}/${name}.key" -subj "/CN=${name}.ibitus.internal" -out "${PKI_DIR}/${name}.csr"
    openssl x509 -req -sha256 -days 7 -in "${PKI_DIR}/${name}.csr" \
        -CA "${PKI_DIR}/ca.pem" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
        -extfile "${PKI_DIR}/${name}.ext" -out "${PKI_DIR}/${name}.pem" 2>/dev/null
done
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
args = ["--uds", "/run/ibitus/arond/arond.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--tpmrm", "/dev/tpmrm0", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--state-dir", "/var/lib/ibitus", "--trust-domain", "ibitus.internal", "--node-id", "ibitus-nvme-vm", "--gateway-peer-uid", "1001", "--ntp-ctl", "/usr/libexec/ibitus/ntp-ctl", "--ntp-config", "/usr/lib/ibitus/ntp.toml", "--allow-unsynced-rtc"]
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
args = ["--uds", "/run/ibitus/pisasud/pisasud.sock", "--socket-mode", "0660", "--allowed-peer-uid", "1001", "--allowed-peer-cgroup", "/system/oquenad", "--state-dir", "/var/lib/ibitus", "--os-version", "0.3.0", "--verity-root-hash", "auto", "--slot-a-root", "/dev/nvme0n1p2", "--slot-a-verity", "/dev/nvme0n1p3", "--slot-b-root", "/dev/nvme0n1p4", "--slot-b-verity", "/dev/nvme0n1p5", "--power-request-path", "/run/ibitus/power-pisasud/power.request", "--esp-linux-dir", "/boot/efi/EFI/Linux"]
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
args = ["--listen", "0.0.0.0:7443", "--uds", "/run/ibitus/oquenad/oquenad.sock", "--socket-mode", "0660", "--ca-cert", "/usr/lib/ibitus/certs/ca.pem", "--server-cert", "/usr/lib/ibitus/certs/server.pem", "--server-key", "/var/lib/ibitus/oquenad/server.key", "--wal-path", "/var/lib/ibitus/tecus/oquenad.jsonl", "--node-id", "ibitus-nvme-vm", "--trust-domain", "ibitus.internal", "--pisasud-uds", "/run/ibitus/pisasud/pisasud.sock", "--pisand-uds", "/run/ibitus/pisand/pisand.sock", "--arond-uds", "/run/ibitus/arond/arond.sock", "--ocad-uds", "/run/ibitus/ocad/ocad.sock", "--maiand-uds", "/run/ibitus/maiand/maiand.sock", "--audit-log", "/run/ibitus/audit/events.jsonl", "--power-request-path", "/run/ibitus/power/power.request", "--luks-device", "/dev/nvme0n1p6", "--require-pq", "true", "--allow-host-reboot"]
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
    --kernel "${KERNEL_IMG}" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 ip=10.0.2.15::10.0.2.2:255.255.255.0:ibitus-nvme:eth0:off" \
    --out-dir "${OUT_DIR}/slot-work"

"${HOST_CRYPTSETUP}" sign-pcr-policy \
    --key-pkcs8-der "${PKI_DIR}/pcr-policy.pk8.der" \
    --key-id installer-pcr-1 \
    --uki "slot-a=${OUT_DIR}/slot-work/ibitus-slot-a.efi" \
    --uki "slot-b=${OUT_DIR}/slot-work/ibitus-slot-b.efi" \
    --out "${OUT_DIR}/pcr-policy.json"

STATE_EXT4="${OUT_DIR}/state.ext4"
truncate -s 32M "${STATE_EXT4}"
mkfs.ext4 -q -F -L ibitus-state -d "${OUT_DIR}/state-seed-input" "${STATE_EXT4}" >/dev/null

"${SCRIPT_DIR}/build-installer-media.sh" \
    --kernel "${KERNEL_IMG}" \
    --installer-bin "${MUSL_DIR}/ibitus-install" \
    --partprobe-bin "${STORAGE_UTILS_DIR}/ibitus-partprobe" \
    --erofs "${OUT_DIR}/ibitus-rootfs.erofs" \
    --verity "${OUT_DIR}/ibitus-rootfs.verity" \
    --verity-env "${OUT_DIR}/ibitus-rootfs.verity.env" \
    --state-ext4 "${STATE_EXT4}" \
    --pcr-policy "${OUT_DIR}/pcr-policy.json" \
    --slot-a-uki "${OUT_DIR}/slot-work/ibitus-slot-a.efi" \
    --slot-b-uki "${OUT_DIR}/slot-work/ibitus-slot-b.efi" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --luks-iterations 1000 \
    --extra-cmdline "console=ttyS0,115200n8" \
    --out-dir "${MEDIA_DIR}"

(cd "${MEDIA_DIR}" && sha256sum -c SHA256SUMS >/dev/null)

echo "==> Step 3/5: Boot 1 — unattended ISO install onto blank 8 GiB virtual NVMe (/dev/nvme0n1)"
truncate -s 8G "${NVME_IMG}"
cp -f "${OVMF_VARS_TEMPLATE}" "${TPM_STATE}/OVMF_VARS.fd"
chmod 600 "${TPM_STATE}/OVMF_VARS.fd"
start_swtpm

qemu-system-x86_64 \
    -machine "q35,smm=on,accel=kvm" \
    -cpu host -smp 2 -m 2048 -nographic -rtc base=utc \
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=raw,file=${TPM_STATE}/OVMF_VARS.fd" \
    -cdrom "${MEDIA_DIR}/ibitus-installer.iso" \
    -drive "id=nvme0,if=none,format=raw,file=${NVME_IMG}" \
    -device "nvme,drive=nvme0,serial=ibitusnvme0" \
    -device virtio-rng-pci \
    -chardev "socket,id=chrtpm,path=${TPM_STATE}/swtpm-sock" \
    -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
    -device "tpm-crb,tpmdev=tpm0" \
    -no-reboot \
    >"${SERIAL_1}" 2>&1 &
QEMU_PID=$!

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while kill -0 "${QEMU_PID}" 2>/dev/null; do
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.25
    else
        echo "ERROR: timed out waiting for unattended installer ISO to complete. Serial log:" >&2
        cat "${SERIAL_1}" >&2 || true
        exit 1
    fi
done
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

if ! grep -Fq "ibitus-install: COMPLETE target=/dev/nvme0n1 luks2=IBTPMv3 esp_verified=true" "${SERIAL_1}"; then
    echo "ERROR: installer did not report COMPLETE. Serial log:" >&2
    cat "${SERIAL_1}" >&2 || true
    exit 1
fi
echo "  Boot 1 installer COMPLETE!"
grep "ibitus-install:" "${SERIAL_1}" | sed 's/^/    /' || true

echo "==> Step 4/5: Offline verification of installed NVMe GPT A/B, LUKS2 header, and ESP"
read -r ESP_START STATE_START < <(
    sfdisk --json "${NVME_IMG}" | python3 -c '
import json, sys
data = json.load(sys.stdin)
parts = data["partitiontable"]["partitions"]
names = [p["name"] for p in parts]
assert names == ["ESP", "root-a", "verity-a", "root-b", "verity-b", "state"], names
by_name = {p["name"]: p for p in parts}
assert by_name["ESP"]["uuid"].lower() == "10000000-2000-4000-8000-000000000001"
assert by_name["state"]["uuid"].lower() == "10000000-2000-4000-8000-000000000006"
print(by_name["ESP"]["start"], by_name["state"]["start"])
'
)
STATE_HDR_TMP="${OUT_DIR}/nvme-state-hdr.bin"
dd if="${NVME_IMG}" of="${STATE_HDR_TMP}" bs=512 skip="${STATE_START}" count=36864 status=none
luks_dump="$(cryptsetup luksDump "${STATE_HDR_TMP}")"
if ! grep -q "aes-xts-plain64" <<< "${luks_dump}"; then
    echo "ERROR: installed NVMe state partition missing valid LUKS2 aes-xts-plain64 header" >&2
    exit 1
fi
rm -f "${STATE_HDR_TMP}"
esp_listing="$(mdir -i "${NVME_IMG}@@$((ESP_START * 512))" -/ ::/EFI)"
for expected in "BOOTX64" "ibitus-slot-a" "ibitus-slot-b" "state-luks" "pcr-policy"; do
    if ! grep -qi "${expected}" <<< "${esp_listing}"; then
        echo "ERROR: installed NVMe ESP missing '${expected}':" >&2
        echo "${esp_listing}" >&2
        exit 1
    fi
done
echo "  offline GPT A/B (6 partitions), LUKS2 header, and ESP artifacts verified!"

echo "==> Step 5/5: Boot 2 — booting installed NVMe disk ALONE under OVMF Secure Boot + same swtpm"
start_swtpm
qemu-system-x86_64 \
    -machine "q35,smm=on,accel=kvm" \
    -cpu host -smp 2 -m 2048 -nographic -rtc base=utc \
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=raw,file=${TPM_STATE}/OVMF_VARS.fd" \
    -drive "id=nvme0,if=none,format=raw,file=${NVME_IMG}" \
    -device "nvme,drive=nvme0,serial=ibitusnvme0" \
    -device virtio-rng-pci \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${HOST_PORT}-:7443" \
    -device "virtio-net-pci,netdev=net0" \
    -chardev "socket,id=chrtpm,path=${TPM_STATE}/swtpm-sock" \
    -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
    -device "tpm-crb,tpmdev=tpm0" \
    -no-reboot \
    >"${SERIAL_2}" 2>&1 &
QEMU_PID=$!

nvme_deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
ibitus_wait_for_log_pattern "${SERIAL_2}" "ipisd: esp mounted (/boot/efi)" "${nvme_deadline}" "${QEMU_PID}"
ibitus_wait_for_log_pattern "${SERIAL_2}" "ipisd: state partition mounted (luks2+ext4)" "${nvme_deadline}" "${QEMU_PID}"
ibitus_wait_for_log_pattern "${SERIAL_2}" "ipisd: started 7 System Cotes" "${nvme_deadline}" "${QEMU_PID}"
ibitus_wait_for_log_pattern "${SERIAL_2}" "oquenad: ready" "${nvme_deadline}" "${QEMU_PID}"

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
deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while ! run_ibctl_op --timeout-secs 1 --output json node info >/dev/null 2>&1; do
    if ! ibitus_before_deadline "${deadline}"; then
        echo "ERROR: timed out waiting for NVMe Boot 2 PQ-mTLS API" >&2
        cat "${SERIAL_2}" >&2 || true
        exit 1
    fi
    sleep 0.2
done

info_json="$(run_ibctl_op --output json node info)"
health_json="$(run_ibctl_op --output json node health)"
storage_json=""
for _ in $(seq 1 75); do
    if storage_json="$(run_ibctl_op --output json storage status 2>/dev/null)"; then
        break
    fi
    sleep 0.2
done
python3 - "${info_json}" "${health_json}" "${storage_json}" <<'PY'
import json, sys
info, health, storage = (json.loads(a) for a in sys.argv[1:4])
assert info["secure_boot_enabled"] is True, info
assert info["tpm_ready"] is True, info
assert info["active_slot"] in ("SLOT_ID_A", "A", "a", 1), info
assert health["dm_verity_enforced"] is True, health
assert storage["encrypted"] is True, storage
assert storage["tpm_pcr_sealed"] is True, storage
print(f"  Boot 2 NVMe verified: slot={info['active_slot']} sb=True verity=True luks2=True pcrs={storage['tpm_pcr_indices']}")
PY
run_ibctl_op --output json aron quote >/dev/null
run_ibctl_op --output json node shutdown --reason "installer-e2e-done" --yes >/dev/null
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""
stop_swtpm

echo "PASS: Full live QEMU/KVM blank-NVMe unattended installer E2E succeeded!"
