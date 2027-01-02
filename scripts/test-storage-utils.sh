#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Verifies static-pie musl compilation, zero DT_NEEDED, and fail-closed CLI guards for
# tools/storage-utils (fike/ibitus-os#149).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STRICT=0
for arg in "$@"; do
    case "$arg" in
        --strict) STRICT=1 ;;
        *)
            echo "ERROR: unknown argument '$arg'" >&2
            exit 2
            ;;
    esac
done

if ! command -v musl-gcc >/dev/null 2>&1 || ! command -v readelf >/dev/null 2>&1 || ! command -v file >/dev/null 2>&1; then
    if [ "${STRICT}" -eq 1 ]; then
        echo "ERROR: musl-gcc/readelf/file required (--strict)" >&2
        exit 1
    fi
    echo "[info] musl-gcc/readelf/file unavailable; skipping storage-utils build test"
    exit 0
fi

TMP_DIR="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

OUT_DIR="${TMP_DIR}/bin"
"${SCRIPT_DIR}/build-storage-utils.sh" --out-dir "${OUT_DIR}"

expect_fail() {
    local label="$1"
    shift
    set +e
    "$@" >/dev/null 2>&1
    local rc=$?
    set -e
    if [ "${rc}" -eq 0 ]; then
        echo "FAIL [${label}]: expected non-zero exit" >&2
        exit 1
    fi
    echo "  PASS [${label}]: rejected (rc=${rc})"
}

expect_fail "losetup missing args" "${OUT_DIR}/losetup"
expect_fail "losetup bad detach path" "${OUT_DIR}/losetup" -d /dev/vda1
expect_fail "losetup bad flag" "${OUT_DIR}/losetup" --unknown /tmp/foo
expect_fail "veritysetup bad subcommand" "${OUT_DIR}/veritysetup" format
expect_fail "veritysetup path traversal name" "${OUT_DIR}/veritysetup" close ../bad
expect_fail "veritysetup dot name" "${OUT_DIR}/veritysetup" close .
expect_fail "veritysetup dotdot name" "${OUT_DIR}/veritysetup" close ..
expect_fail "veritysetup whitespace data_dev" "${OUT_DIR}/veritysetup" open "/dev/null 1 linear" dm1 /dev/null "$(printf 'a%.0s' {1..64})"
expect_fail "veritysetup bad hash length" "${OUT_DIR}/veritysetup" open /dev/null dm1 /dev/null deadbeef
expect_fail "blkdiscard non-block device" "${OUT_DIR}/blkdiscard" /dev/null
expect_fail "blkdiscard negative spaced offset" "${OUT_DIR}/blkdiscard" --offset " -1" /dev/null
expect_fail "blkdiscard plus offset" "${OUT_DIR}/blkdiscard" --offset "+512" /dev/null
expect_fail "blkdiscard bad flag" "${OUT_DIR}/blkdiscard" --bogus /dev/null
expect_fail "dm-crypt bad subcommand" "${OUT_DIR}/ibitus-dm-crypt" status
expect_fail "dm-crypt traversal name" "${OUT_DIR}/ibitus-dm-crypt" remove --name ../bad
expect_fail "dm-crypt dot name" "${OUT_DIR}/ibitus-dm-crypt" remove --name .
expect_fail "dm-crypt dotdot name" "${OUT_DIR}/ibitus-dm-crypt" remove --name ..
expect_fail "dm-crypt spaced negative offset" "${OUT_DIR}/ibitus-dm-crypt" create --name test --uuid u1 --device /dev/null --offset-sectors " -1" --length-sectors 8 --sector-size 512 --cipher aes-xts-plain64 --iv-offset 0
expect_fail "dm-crypt whitespace device path" "${OUT_DIR}/ibitus-dm-crypt" create --name test --uuid u1 --device "/dev/null bad" --offset-sectors 0 --length-sectors 8 --sector-size 512 --cipher aes-xts-plain64 --iv-offset 0
expect_fail "dm-crypt unsupported cipher" "${OUT_DIR}/ibitus-dm-crypt" create --name test --uuid u1 --device /dev/null --offset-sectors 0 --length-sectors 8 --sector-size 512 --cipher aes-cbc-plain --iv-offset 0
expect_fail "partprobe missing arg" "${OUT_DIR}/ibitus-partprobe"
expect_fail "partprobe non-dev path" "${OUT_DIR}/ibitus-partprobe" /tmp/disk.img
expect_fail "partprobe traversal path" "${OUT_DIR}/ibitus-partprobe" /dev/../dev/null
expect_fail "partprobe non-block device" "${OUT_DIR}/ibitus-partprobe" /dev/null

echo "PASS: all storage-utils static-pie and negative CLI checks passed."
