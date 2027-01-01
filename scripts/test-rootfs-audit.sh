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
    mkdir -p "${dest}/usr/libexec/ibitus" "${dest}/usr/lib/ibitus"
    local bin
    for bin in ipisd oquenad arond ocad pisand maiand pisasud ntp-daemon ntp-ctl; do
        printf '#!/bin/empty\n' > "${dest}/usr/libexec/ibitus/${bin}"
        chmod 0755 "${dest}/usr/libexec/ibitus/${bin}"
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

echo "PASS: all rootfs pre-pack audit tests passed."
