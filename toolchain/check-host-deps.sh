#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

echo "==> Inspecting local host image/PoC toolchain availability"
tools=(
    rustc
    cargo
    protoc
    gpgv
    mkfs.erofs
    veritysetup
    ukify
    sbsign
    sbattach
    sbverify
    qemu-system-x86_64
    swtpm
    sfdisk
    mdir
    mcopy
    mkfs.vfat
    mkfs.ext4
    debugfs
    cryptsetup
    openssl
    pahole
    musl-gcc
    shellcheck
)

missing=0
for tool in "${tools[@]}"; do
    if path="$(command -v "${tool}" 2>/dev/null)"; then
        printf "  [ok]      %-20s -> %s\n" "${tool}" "${path}"
    else
        printf "  [missing] %-20s (available in toolchain/Dockerfile)\n" "${tool}"
        missing=$((missing + 1))
    fi
done

echo "==> Check complete (${missing} optional host tools delegated to container toolchain)."
