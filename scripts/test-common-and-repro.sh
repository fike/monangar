#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Unit tests for scripts/lib/common.sh, build-uki-disk.sh negative guards,
# RFC 6979 deterministic ECDSA signing, and 2-build bit-for-bit UKI/disk reproducibility.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TMP_DIR="$(mktemp -d)"
REPO_TMP=""
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${TMP_DIR}"
    if [ -n "${REPO_TMP}" ] && [ -d "${REPO_TMP}" ]; then
        rm -rf "${REPO_TMP}"
    fi
}
trap cleanup EXIT

echo "==> Testing scripts/lib/common.sh helpers"
REAL_SUB="${TMP_DIR}/real"
mkdir -p "${REAL_SUB}/nested"
ln -s "${REAL_SUB}" "${TMP_DIR}/sym"

if ibitus_reject_symlink_path "--test" "${TMP_DIR}/sym/" >/dev/null 2>&1; then
    echo "FAIL: ibitus_reject_symlink_path accepted trailing-slash symlink" >&2
    exit 1
fi
if ibitus_validate_safe_dir "--test" "${TMP_DIR}/sym/nested" "${REPO_ROOT}" --allow-tmp >/dev/null 2>&1; then
    echo "FAIL: ibitus_validate_safe_dir accepted symlinked ancestor" >&2
    exit 1
fi
if ! ibitus_validate_safe_dir "--test" "${REAL_SUB}/nested" "${REPO_ROOT}" --allow-tmp >/dev/null 2>&1; then
    echo "FAIL: ibitus_validate_safe_dir rejected clean temp dir" >&2
    exit 1
fi
if ibitus_validate_safe_dir "--test" "${REAL_SUB}/../escape" "${REPO_ROOT}" --allow-tmp >/dev/null 2>&1; then
    echo "FAIL: ibitus_validate_safe_dir accepted '..' traversal" >&2
    exit 1
fi
echo "  PASS [symlink & safe-dir guards]"

ibitus_validate_semver_version "kernel" "6.12.121" '^[0-9]+\.[0-9]+(\.[0-9]+)?$'
ibitus_validate_semver_version "ntpd-rs" "1.9.0-rc.1" '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$'
for bad_ver in "../evil" "6.12.121;rm" "6.12.121/x" ""; do
    if ibitus_validate_semver_version "kernel" "${bad_ver}" '^[0-9]+\.[0-9]+(\.[0-9]+)?$' >/dev/null 2>&1; then
        echo "FAIL: ibitus_validate_semver_version accepted '${bad_ver}'" >&2
        exit 1
    fi
done
echo "  PASS [semver validation]"

t0="$(ibitus_monotonic_now)"
dl="$(ibitus_monotonic_deadline 5)"
ibitus_before_deadline "${dl}"
el="$(ibitus_monotonic_elapsed "${t0}")"
python3 - "${el}" <<'PY'
import sys
assert float(sys.argv[1]) >= 0.0
PY
past="$(ibitus_monotonic_deadline -1)"
if ibitus_before_deadline "${past}"; then
    echo "FAIL: past deadline reported as unexpired" >&2
    exit 1
fi
echo "  PASS [monotonic clock helpers]"

SRC_PART="${TMP_DIR}/part.bin"
DST_DISK="${TMP_DIR}/disk.bin"
truncate -s $((4 * 1024 * 1024)) "${SRC_PART}"
truncate -s $((6 * 1024 * 1024)) "${DST_DISK}"
python3 - "${SRC_PART}" <<'PY'
import sys
with open(sys.argv[1], "r+b") as fh:
    fh.seek(2 * 1024 * 1024 + 123)
    fh.write(b"IBITUS-SPARSE-MARKER")
PY
ibitus_write_sparse_partition "${SRC_PART}" "${DST_DISK}" 2048
python3 - "${DST_DISK}" <<'PY'
import sys
with open(sys.argv[1], "rb") as fh:
    fh.seek(2048 * 512 + 2 * 1024 * 1024 + 123)
    assert fh.read(20) == b"IBITUS-SPARSE-MARKER"
PY
echo "  PASS [sparse partition writer]"

LOG_TEST="${TMP_DIR}/sample.log"
printf 'booting\nREADY_MARKER\n' > "${LOG_TEST}"
dl="$(ibitus_monotonic_deadline 2)"
ibitus_wait_for_log_pattern "${LOG_TEST}" "READY_MARKER" "${dl}"
if ibitus_wait_for_log_pattern "${LOG_TEST}" "ABSENT_MARKER" "$(ibitus_monotonic_deadline 0.1)"; then
    echo "FAIL: wait_for_log_pattern matched absent marker" >&2
    exit 1
fi
echo "  PASS [log pattern wait helper]"

echo "==> Testing OpenSSL RFC 6979 deterministic ECDSA signing"
EC_KEY="${TMP_DIR}/ec.pem"
EC_CERT="${TMP_DIR}/ec.crt"
openssl ecparam -name prime256v1 -genkey -noout -out "${EC_KEY}"
openssl req -new -x509 -key "${EC_KEY}" -subj "/CN=ibitus-test-ec" -days 365 -out "${EC_CERT}" 2>/dev/null
sig1="$(printf 'ibitus-rfc6979' | openssl dgst -sha256 -sigopt nonce-type:1 -sign "${EC_KEY}" | sha256sum | awk '{print $1}')"
sig2="$(printf 'ibitus-rfc6979' | openssl dgst -sha256 -sigopt nonce-type:1 -sign "${EC_KEY}" | sha256sum | awk '{print $1}')"
if [ "${sig1}" != "${sig2}" ]; then
    echo "FAIL: OpenSSL RFC 6979 ECDSA signing was non-deterministic (${sig1} != ${sig2})" >&2
    exit 1
fi
echo "  PASS [RFC 6979 ECDSA deterministic signatures]"

echo "==> Testing build-uki-disk.sh negative guards & empty --extra-cmdline"
BUILD_UKI="${SCRIPT_DIR}/build-uki-disk.sh"
"${BUILD_UKI}" --dry-run --extra-cmdline "" --kernel /k --erofs /e --verity /v --verity-env /ve --uefi-key /uk --uefi-cert /uc >/dev/null
echo "  PASS [--extra-cmdline \"\" accepted]"
prod_dry="$("${BUILD_UKI}" --dry-run --prod-profile --extra-cmdline "" --kernel /k --erofs /e --verity /v --verity-env /ve --uefi-key /uk --uefi-cert /uc)"
if ! grep -Fq -- "--require-luks2 --require-watchdog" <<< "${prod_dry}"; then
    echo "FAIL: --prod-profile dry-run missing strict PID 1 flags: ${prod_dry}" >&2
    exit 1
fi
echo "  PASS [--prod-profile dry-run emits --require-luks2 --require-watchdog]"

echo "==> Testing enroll-ovmf-vars.sh non-snakeoil Secure Boot enrollment"
if [ -f /usr/share/OVMF/OVMF_VARS_4M.fd ] && [ -f /usr/share/ovmf/PkKek-1-snakeoil.pem ] \
    && /usr/bin/python3 -c 'import cryptography' >/dev/null 2>&1; then
    CUSTOM_OVMF_DIR="${TMP_DIR}/ovmf-custom"
    "${SCRIPT_DIR}/enroll-ovmf-vars.sh" --out-dir "${CUSTOM_OVMF_DIR}" >/dev/null
    /usr/bin/python3 - "${CUSTOM_OVMF_DIR}" <<'PY'
import os, subprocess, sys
d = sys.argv[1]
vars_buf = open(os.path.join(d, "OVMF_VARS_4M.custom.fd"), "rb").read()
assert len(vars_buf) == 540_672
for role in ("pk", "kek", "db"):
    der = subprocess.check_output(["openssl", "x509", "-in", os.path.join(d, f"{role}.crt"), "-outform", "DER"])
    assert der in vars_buf, f"missing {role} DER in custom OVMF_VARS"
snake = subprocess.check_output(["openssl", "x509", "-in", "/usr/share/ovmf/PkKek-1-snakeoil.pem", "-outform", "DER"])
assert snake not in vars_buf, "snakeoil cert leaked into custom OVMF_VARS!"
PY
    echo "  PASS [enroll-ovmf-vars.sh enrolled custom PK/KEK/db with zero snakeoil bytes]"
else
    echo "  [info] skipped enroll-ovmf-vars.sh test (OVMF templates or python3-cryptography unavailable)"
fi

# Negative test: --luks-keyfile with 31 bytes must fail closed.
SHORT_KEY="${TMP_DIR}/short.key"
dd if=/dev/zero bs=1 count=31 of="${SHORT_KEY}" status=none
touch "${TMP_DIR}/dummy.k" "${TMP_DIR}/dummy.e" "${TMP_DIR}/dummy.v"
cat > "${TMP_DIR}/dummy.env" <<'EOF'
DATA_BLOCKS=1
NUM_SECTORS=8
HASH_START_BLOCK=1
ROOT_HASH=1111111111111111111111111111111111111111111111111111111111111111
SALT=2222222222222222222222222222222222222222222222222222222222222222
EOF
set +e
luks_err="$("${BUILD_UKI}" \
    --luks-keyfile "${SHORT_KEY}" \
    --kernel "${TMP_DIR}/dummy.k" \
    --erofs "${TMP_DIR}/dummy.e" \
    --verity "${TMP_DIR}/dummy.v" \
    --verity-env "${TMP_DIR}/dummy.env" \
    --uefi-key "${EC_KEY}" \
    --uefi-cert "${EC_CERT}" \
    --out-dir "${REPO_ROOT}/out/test-luks-short" 2>&1)"
luks_rc=$?
set -e
rm -rf "${REPO_ROOT}/out/test-luks-short"
if [ "${luks_rc}" -eq 0 ] || ! grep -Fq "at least 32 raw bytes" <<< "${luks_err}"; then
    echo "FAIL: short LUKS2 keyfile was not rejected properly (rc=${luks_rc}): ${luks_err}" >&2
    exit 1
fi
echo "  PASS [LUKS2 keyfile < 32 bytes rejected]"

echo "==> Testing build-release-images.sh dry-run & negative guards"
BUILD_REL_IMG="${SCRIPT_DIR}/build-release-images.sh"
rel_dry="$("${BUILD_REL_IMG}" --dry-run --tag v0.3.0)"
if ! grep -Fq "monangar-v0.3.0-disk-x86_64.img.zst" <<< "${rel_dry}" \
    || ! grep -Fq "monangar-v0.3.0-installer-x86_64.iso" <<< "${rel_dry}"; then
    echo "FAIL: build-release-images.sh --dry-run missing expected asset names: ${rel_dry}" >&2
    exit 1
fi
if "${BUILD_REL_IMG}" --dry-run --tag v0.3.0 --uefi-key /tmp/snakeoil.key --uefi-cert /tmp/snakeoil.pem >/dev/null 2>&1; then
    echo "FAIL: build-release-images.sh accepted snakeoil UEFI paths" >&2
    exit 1
fi
if "${BUILD_REL_IMG}" --dry-run --tag v0.3.0 --require-uefi-key >/dev/null 2>&1; then
    echo "FAIL: build-release-images.sh accepted --require-uefi-key without key/cert" >&2
    exit 1
fi
echo "  PASS [build-release-images.sh dry-run & snakeoil/--require-uefi-key guards]"

KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
KERNEL_IMG="${IBITUS_KERNEL_IMG:-${REPO_ROOT}/cache/vmlinuz-${KERNEL_VERSION}-ibitus}"
if [ -f "${KERNEL_IMG}" ] && command -v mkfs.erofs >/dev/null 2>&1 && command -v veritysetup >/dev/null 2>&1 \
    && command -v sbsign >/dev/null 2>&1 && command -v mkfs.ext4 >/dev/null 2>&1 && [ -x /usr/bin/ukify ]; then
    echo "==> Testing 2-build bit-for-bit UKI + GPT + ext4 reproducibility (ECDSA, RSA, --disk-uuid-seed)"
    mkdir -p "${REPO_ROOT}/out"
    REPO_TMP="$(mktemp -d "${REPO_ROOT}/out/repro-test-XXXXXX")"
    ROOTFS="${REPO_TMP}/rootfs"
    mkdir -p "${ROOTFS}/usr/libexec/ibitus"
    printf 'stub\n' > "${ROOTFS}/usr/libexec/ibitus/ipisd"
    chmod 0755 "${ROOTFS}/usr/libexec/ibitus/ipisd"
    chmod -R u-s,g-s,go-w "${ROOTFS}"
    "${SCRIPT_DIR}/build-erofs-verity.sh" --allow-minimal-rootfs --rootfs-dir "${ROOTFS}" --out-dir "${REPO_TMP}/erofs" >/dev/null

    SEED_DIR="${REPO_TMP}/state-seed"
    mkdir -p "${SEED_DIR}/data"
    printf 'seed-data\n' > "${SEED_DIR}/data/hello.txt"
    chmod 0755 "${SEED_DIR}" "${SEED_DIR}/data"
    chmod 0644 "${SEED_DIR}/data/hello.txt"

    run_uki_pair() {
        local label="$1"
        local key="$2"
        local cert="$3"
        local extra_seed="${4:-}"
        local args=(
            --format-state
            --state-seed-dir "${SEED_DIR}"
            --kernel "${KERNEL_IMG}"
            --erofs "${REPO_TMP}/erofs/ibitus-rootfs.erofs"
            --verity "${REPO_TMP}/erofs/ibitus-rootfs.verity"
            --verity-env "${REPO_TMP}/erofs/ibitus-rootfs.verity.env"
            --uefi-key "${key}"
            --uefi-cert "${cert}"
            --extra-cmdline ""
        )
        if [ -n "${extra_seed}" ]; then
            args+=(--disk-uuid-seed "${extra_seed}")
        fi
        "${BUILD_UKI}" "${args[@]}" --out-dir "${REPO_TMP}/${label}-1" >/dev/null
        sleep 1
        "${BUILD_UKI}" "${args[@]}" --out-dir "${REPO_TMP}/${label}-2" >/dev/null
        local f h1 h2
        for f in ibitus-slot-a.efi ibitus-slot-b.efi ibitus-disk.img; do
            h1="$(sha256sum "${REPO_TMP}/${label}-1/${f}" | awk '{print $1}')"
            h2="$(sha256sum "${REPO_TMP}/${label}-2/${f}" | awk '{print $1}')"
            if [ "${h1}" != "${h2}" ]; then
                echo "FAIL [${label}]: ${f} non-reproducible (${h1} != ${h2})" >&2
                exit 1
            fi
        done
        echo "  PASS [${label}: bit-for-bit identical Slot A/B UKI + GPT disk + ext4 state]"
    }

    run_uki_pair "ecdsa" "${EC_KEY}" "${EC_CERT}" ""

    RSA_KEY="${TMP_DIR}/rsa.pem"
    RSA_CERT="${TMP_DIR}/rsa.crt"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${RSA_KEY}" 2>/dev/null
    openssl req -new -x509 -key "${RSA_KEY}" -subj "/CN=ibitus-test-rsa" -days 365 -out "${RSA_CERT}" 2>/dev/null
    run_uki_pair "rsa" "${RSA_KEY}" "${RSA_CERT}" ""

    run_uki_pair "seed-a" "${EC_KEY}" "${EC_CERT}" "node-a"
    "${BUILD_UKI}" \
        --format-state \
        --state-seed-dir "${SEED_DIR}" \
        --kernel "${KERNEL_IMG}" \
        --erofs "${REPO_TMP}/erofs/ibitus-rootfs.erofs" \
        --verity "${REPO_TMP}/erofs/ibitus-rootfs.verity" \
        --verity-env "${REPO_TMP}/erofs/ibitus-rootfs.verity.env" \
        --uefi-key "${EC_KEY}" \
        --uefi-cert "${EC_CERT}" \
        --disk-uuid-seed "node-b" \
        --extra-cmdline "" \
        --out-dir "${REPO_TMP}/seed-b" >/dev/null
    uuid_a="$(sfdisk --json "${REPO_TMP}/seed-a-1/ibitus-disk.img" | python3 -c 'import json,sys; print(json.load(sys.stdin)["partitiontable"]["id"])')"
    uuid_b="$(sfdisk --json "${REPO_TMP}/seed-b/ibitus-disk.img" | python3 -c 'import json,sys; print(json.load(sys.stdin)["partitiontable"]["id"])')"
    if [ "${uuid_a}" = "${uuid_b}" ]; then
        echo "FAIL: --disk-uuid-seed node-a and node-b produced identical GPT label-id (${uuid_a})" >&2
        exit 1
    fi
    echo "  PASS [--disk-uuid-seed produces distinct reproducible GPT/state UUIDs]"

    if command -v zstd >/dev/null 2>&1 && command -v mmd >/dev/null 2>&1 && command -v mcopy >/dev/null 2>&1 \
        && command -v mkfs.vfat >/dev/null 2>&1; then
        echo "==> Testing 2-build bit-for-bit installer ISO/UKI/iPXE reproducibility"
        INST_STUB="${REPO_TMP}/inst-stub"
        printf 'stub-installer\n' > "${INST_STUB}"
        chmod 0755 "${INST_STUB}"
        INST_STATE="${REPO_TMP}/inst-state.ext4"
        mkdir -p "${REPO_TMP}/inst-empty"
        find "${REPO_TMP}/inst-empty" -exec touch -h -d "@1765641600" {} +
        truncate -s 32M "${INST_STATE}"
        E2FSPROGS_FAKE_TIME=1765641600 mkfs.ext4 -q -F \
            -U 66666666-7777-4888-8999-aaaaaaaaaaaa \
            -E "hash_seed=66666666-7777-4888-8999-aaaaaaaaaaaa,root_owner=0:0" \
            -O ^orphan_file,^metadata_csum_seed \
            -L ibitus-state \
            -d "${REPO_TMP}/inst-empty" \
            "${INST_STATE}" >/dev/null
        INST_PCR="${REPO_TMP}/inst-pcr.json"
        printf '{"version":1,"entries":[]}\n' > "${INST_PCR}"
        for idx in 1 2; do
            "${SCRIPT_DIR}/build-installer-media.sh" \
                --os-version 0.3.0 \
                --kernel "${KERNEL_IMG}" \
                --installer-bin "${INST_STUB}" \
                --partprobe-bin "${INST_STUB}" \
                --erofs "${REPO_TMP}/erofs/ibitus-rootfs.erofs" \
                --verity "${REPO_TMP}/erofs/ibitus-rootfs.verity" \
                --verity-env "${REPO_TMP}/erofs/ibitus-rootfs.verity.env" \
                --state-ext4 "${INST_STATE}" \
                --pcr-policy "${INST_PCR}" \
                --slot-a-uki "${REPO_TMP}/ecdsa-1/ibitus-slot-a.efi" \
                --slot-b-uki "${REPO_TMP}/ecdsa-1/ibitus-slot-b.efi" \
                --uefi-key "${EC_KEY}" \
                --uefi-cert "${EC_CERT}" \
                --luks-iterations 100000 \
                --extra-cmdline "" \
                --source-date-epoch 1765641600 \
                --out-dir "${REPO_TMP}/inst-${idx}" >/dev/null
            if [ "${idx}" -eq 1 ]; then
                sleep 1
            fi
        done
        for f in ibitus-installer.efi ibitus-installer.iso ibitus-installer.ipxe; do
            h1="$(sha256sum "${REPO_TMP}/inst-1/${f}" | awk '{print $1}')"
            h2="$(sha256sum "${REPO_TMP}/inst-2/${f}" | awk '{print $1}')"
            if [ "${h1}" != "${h2}" ]; then
                echo "FAIL [installer]: ${f} non-reproducible (${h1} != ${h2})" >&2
                exit 1
            fi
        done
        echo "  PASS [installer: bit-for-bit identical ibitus-installer.{efi,iso,ipxe}]"
    fi
else
    echo "  [info] skipped full UKI/disk 2-build reproducibility test (cached kernel or UKI tools unavailable)"
fi

echo "PASS: all common.sh and reproducibility checks passed."
