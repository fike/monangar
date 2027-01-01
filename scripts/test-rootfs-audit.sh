#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Fast unit tests for scripts/build-erofs-verity.sh pre-pack rootfs binary parity audit.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_EROFS="${SCRIPT_DIR}/build-erofs-verity.sh"

TMP_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

make_valid_rootfs() {
    local dest="$1"
    rm -rf "${dest}"
    mkdir -p "${dest}/usr/libexec/ibitus" "${dest}/usr/lib/ibitus" "${dest}/usr/sbin"
    local bin
    for bin in ipisd oquenad arond ocad pisand maiand pisasud ntp-daemon ntp-ctl; do
        printf '#!/bin/empty\n' > "${dest}/usr/libexec/ibitus/${bin}"
        chmod 0755 "${dest}/usr/libexec/ibitus/${bin}"
    done
    local util
    for util in cryptsetup ibitus-dm-crypt losetup veritysetup blkdiscard; do
        printf '#!/bin/empty\n' > "${dest}/usr/sbin/${util}"
        chmod 0755 "${dest}/usr/sbin/${util}"
    done
    cat > "${dest}/usr/lib/ibitus/system-cotes.toml" <<'EOF'
# SPDX-License-Identifier: Apache-2.0
schema_version = 1

[[cotes]]
name = "ntp-daemon"
exec_path = "/usr/libexec/ibitus/ntp-daemon"
memory_max_bytes = 67108864
pids_max = 64
EOF
    chmod 0644 "${dest}/usr/lib/ibitus/system-cotes.toml"
    chmod -R u-s,g-s,go-w "${dest}"
}

expect_audit_fail() {
    local label="$1"
    local rootfs="$2"
    local needle="$3"
    local out
    set +e
    out="$("${BUILD_EROFS}" --audit-only --rootfs-dir "${rootfs}" 2>&1)"
    local rc=$?
    set -e
    if [ "${rc}" -eq 0 ]; then
        echo "FAIL [${label}]: expected non-zero exit, got 0" >&2
        exit 1
    fi
    if ! grep -Fq "${needle}" <<< "${out}"; then
        echo "FAIL [${label}]: expected error containing '${needle}', got: ${out}" >&2
        exit 1
    fi
    echo "  PASS [${label}]: rejected (rc=${rc})"
}

echo "==> Testing build-erofs-verity.sh pre-pack rootfs binary parity audit"

ROOTFS="${TMP_DIR}/rootfs"
make_valid_rootfs "${ROOTFS}"
"${BUILD_EROFS}" --audit-only --rootfs-dir "${ROOTFS}" >/dev/null
echo "  PASS [positive: valid full rootfs]: accepted"

# Negative 1: missing daemon declared in rootfs-manifest.toml
make_valid_rootfs "${ROOTFS}"
rm -f "${ROOTFS}/usr/libexec/ibitus/ntp-daemon"
expect_audit_fail "negative: missing ntp-daemon" "${ROOTFS}" "missing from staged rootfs: /usr/libexec/ibitus/ntp-daemon"

# Negative 1b: missing storage utility declared in rootfs-manifest.toml
make_valid_rootfs "${ROOTFS}"
rm -f "${ROOTFS}/usr/sbin/cryptsetup"
expect_audit_fail "negative: missing cryptsetup" "${ROOTFS}" "missing from staged rootfs: /usr/sbin/cryptsetup"

# Negative 2: non-executable daemon mode (0644)
make_valid_rootfs "${ROOTFS}"
chmod 0644 "${ROOTFS}/usr/libexec/ibitus/ntp-daemon"
expect_audit_fail "negative: non-executable ntp-daemon" "${ROOTFS}" "must have mode 0755 or 0555"

# Negative 3: group-writable ipisd (0775)
make_valid_rootfs "${ROOTFS}"
chmod 0775 "${ROOTFS}/usr/libexec/ibitus/ipisd"
expect_audit_fail "negative: group-writable ipisd" "${ROOTFS}" "must have mode 0755 or 0555"

# Negative 4: one-shot CLI ntp-ctl registered as [[cotes]] in system-cotes.toml
make_valid_rootfs "${ROOTFS}"
cat >> "${ROOTFS}/usr/lib/ibitus/system-cotes.toml" <<'EOF'

[[cotes]]
name = "ntp-ctl"
exec_path = "/usr/libexec/ibitus/ntp-ctl"
memory_max_bytes = 33554432
pids_max = 16
EOF
expect_audit_fail "negative: ntp-ctl supervised as daemon" "${ROOTFS}" "must not be supervised as a [[cotes]] daemon"

# Negative 5: >1 MiB regular file hiding a PEM private key beyond 1.1 MiB (streaming scan)
make_valid_rootfs "${ROOTFS}"
python3 - "${ROOTFS}/usr/lib/ibitus/big.blob" <<'PY'
import sys
with open(sys.argv[1], "wb") as fh:
    fh.write(b"A" * (1150 * 1024))
    pem_begin = b"-----BEGIN " + b"PRIVATE KEY-----\n"
    pem_end = b"-----END " + b"PRIVATE KEY-----\n"
    fh.write(b"\n" + pem_begin + b"MIIBVQIBADANBgkqhkiG9w0BAQEFAASCAT8=\n" + pem_end)
PY
chmod 0644 "${ROOTFS}/usr/lib/ibitus/big.blob"
expect_audit_fail "negative: PEM private key past 1 MiB" "${ROOTFS}" "PEM PRIVATE KEY material detected"

# Negative 6: versioned banned interpreters and forbidden network utilities
for bad_bin in python3.12 bash5 curl; do
    make_valid_rootfs "${ROOTFS}"
    mkdir -p "${ROOTFS}/usr/bin"
    printf 'stub\n' > "${ROOTFS}/usr/bin/${bad_bin}"
    chmod 0755 "${ROOTFS}/usr/bin/${bad_bin}"
    expect_audit_fail "negative: banned binary ${bad_bin}" "${ROOTFS}" "banned shell/interpreter basename '${bad_bin}'"
done

# Negative 7: forbidden private key extensions (.p12, .agekey)
for bad_ext in test.p12 test.agekey; do
    make_valid_rootfs "${ROOTFS}"
    printf 'secret\n' > "${ROOTFS}/usr/lib/ibitus/${bad_ext}"
    chmod 0644 "${ROOTFS}/usr/lib/ibitus/${bad_ext}"
    expect_audit_fail "negative: key extension ${bad_ext}" "${ROOTFS}" "forbidden private key file '${bad_ext}'"
done

# Negative 8: special file (FIFO) rejected
make_valid_rootfs "${ROOTFS}"
mkfifo "${ROOTFS}/usr/lib/ibitus/bad.fifo"
chmod 0644 "${ROOTFS}/usr/lib/ibitus/bad.fifo"
expect_audit_fail "negative: FIFO special file" "${ROOTFS}" "unsupported special file type"

# Negative 9: trailing '/' symlink on --rootfs-dir and symlinked ancestor on --out-dir
make_valid_rootfs "${ROOTFS}"
ln -s "${ROOTFS}" "${TMP_DIR}/rootfs-link"
expect_audit_fail "negative: symlinked --rootfs-dir with trailing /" "${TMP_DIR}/rootfs-link/" "refusing symlink component"

OUT_REAL="${TMP_DIR}/out-real"
mkdir -p "${OUT_REAL}"
ln -s "${OUT_REAL}" "${TMP_DIR}/out-link"
set +e
out_sym="$("${BUILD_EROFS}" --audit-only --rootfs-dir "${ROOTFS}" --out-dir "${TMP_DIR}/out-link/sub" 2>&1)"
rc_sym=$?
set -e
if [ "${rc_sym}" -eq 0 ] || ! grep -Fq "refusing symlink component" <<< "${out_sym}"; then
    echo "FAIL [negative: symlinked ancestor --out-dir]: rc=${rc_sym}, out=${out_sym}" >&2
    exit 1
fi
echo "  PASS [negative: symlinked ancestor --out-dir]: rejected (rc=${rc_sym})"

echo "PASS: all rootfs pre-pack audit tests passed."
