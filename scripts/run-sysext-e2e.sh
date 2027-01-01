#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Functional, reproducibility, signed .ko, and QEMU/KVM + OVMF Secure Boot + swtpm E2E
# verification for scripts/build-sysext.sh (fike/monangar#7).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_SYSEXT="${SCRIPT_DIR}/build-sysext.sh"

DRY_RUN=0
SKIP_QEMU=0
REQUIRE_QEMU=0
BOOT_TIMEOUT_SECS="${IBITUS_SYSEXT_TIMEOUT:-30}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
KERNEL_IMG="${IBITUS_KERNEL_IMG:-${REPO_ROOT}/cache/vmlinuz-${KERNEL_VERSION}-ibitus}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/OVMF/OVMF_VARS_4M.snakeoil.fd}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-qemu] [--require-qemu] [--timeout SECS]

Runs negative pre-pack audits, deterministic build reproducibility checks, signed/tampered
kernel module (.ko / .ko.zst) CMS verification, pisasud contract checks, and QEMU/KVM +
OVMF Secure Boot + swtpm EROFS/dm-verity read-only sysext mount verification.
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
        --skip-qemu)
            SKIP_QEMU=1
            shift
            ;;
        --require-qemu)
            REQUIRE_QEMU=1
            shift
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

if ! [[ "${BOOT_TIMEOUT_SECS}" =~ ^[0-9]+$ ]] || [ "${BOOT_TIMEOUT_SECS}" -lt 1 ]; then
    echo "ERROR: --timeout must be >= 1 integer seconds, got '${BOOT_TIMEOUT_SECS}'" >&2
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would run negative pre-pack audit rejections (/bin/sh, SUID, writable mode, private key, executable firmware, escaping symlink, unsigned/unsupported .ko)"
    echo "[dry-run] Would verify deterministic reproducibility across two builds (identical .erofs, .verity, .roothash, .sig, .manifest.json SHA-256) and pisasud sysext contract"
    echo "[dry-run] Would verify positive signed .ko/.ko.zst CMS acceptance and fail-closed rejection on 1-byte tampered or untrusted .ko"
    echo "[dry-run] Would boot QEMU/KVM + OVMF Secure Boot + swtpm with readonly virtio sysext drives to verify dm-verity+EROFS mount and 1-byte tamper EIO rejection"
    exit 0
fi

for req in mkfs.erofs veritysetup openssl python3 awk; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

WORK_DIR="$(mktemp -d "${REPO_ROOT}/out/sysext-e2e-XXXXXX" 2>/dev/null || mktemp -d)"
QEMU_PID=""
TPM_STATE=""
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

# shellcheck disable=SC2329
cleanup() {
    set +e
    if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null || true
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    if [ -n "${TPM_STATE}" ]; then
        stop_pid_file "${TPM_STATE}/swtpm.pid"
    fi
    if [ -n "${SNAKEOIL_TMP_KEY}" ] && [ -f "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT INT TERM

mkdir -p "${WORK_DIR}/keys"
SYSEXT_KEY="${WORK_DIR}/keys/sysext.ed25519.key"
SYSEXT_PUB="${WORK_DIR}/keys/sysext.ed25519.pub"
openssl genpkey -algorithm Ed25519 -out "${SYSEXT_KEY}"
chmod 0600 "${SYSEXT_KEY}"
openssl pkey -in "${SYSEXT_KEY}" -pubout -out "${SYSEXT_PUB}"

make_base_sysext_src() {
    local dst="$1"
    rm -rf "${dst}"
    mkdir -p "${dst}/usr/lib/firmware/ibitus" "${dst}/usr/lib/extension-release.d"
    python3 - "${dst}/usr/lib/firmware/ibitus/nic-test.bin" <<'PY'
import hashlib, sys

out_path = sys.argv[1]
buf = bytearray()
block = b"ibitus-nic-firmware-v0.2.0"
for i in range(512):
    block = hashlib.sha256(block + i.to_bytes(4, "big")).digest()
    buf.extend(block)
with open(out_path, "wb") as fh:
    fh.write(buf)
PY
    cat > "${dst}/usr/lib/extension-release.d/extension-release.nic-firmware" <<'EOF'
ID=ibitusos
VERSION_ID=0.2.0
EOF
    chmod 0755 "${dst}" "${dst}/usr" "${dst}/usr/lib" "${dst}/usr/lib/firmware" "${dst}/usr/lib/firmware/ibitus" "${dst}/usr/lib/extension-release.d"
    chmod 0644 "${dst}/usr/lib/firmware/ibitus/nic-test.bin" "${dst}/usr/lib/extension-release.d/extension-release.nic-firmware"
}

expect_build_failure() {
    local label="$1"
    local src_dir="$2"
    local out_dir="$3"
    shift 3
    set +e
    local err_out
    err_out="$("${BUILD_SYSEXT}" \
        --name nic-firmware \
        --version 0.2.0 \
        --src-dir "${src_dir}" \
        --out-dir "${out_dir}" \
        --signing-key "${SYSEXT_KEY}" \
        --key-id e2e-test \
        "$@" 2>&1)"
    local rc=$?
    set -e
    if [ "${rc}" -eq 0 ]; then
        echo "ERROR: negative test '${label}' unexpectedly succeeded!" >&2
        exit 1
    fi
    echo "  PASS [negative: ${label}] rejected (rc=${rc}): ${err_out%%$'\n'*}"
}

echo "==> Step 1/5: Negative pre-pack audit rejection tests"
# 1a. /bin/sh present
neg_sh="${WORK_DIR}/neg-sh"
make_base_sysext_src "${neg_sh}"
mkdir -p "${neg_sh}/bin"
printf '#!/bin/sh\n' > "${neg_sh}/bin/sh"
chmod 0755 "${neg_sh}/bin/sh"
expect_build_failure "banned /bin/sh" "${neg_sh}" "${WORK_DIR}/out-neg-sh"

# 1b. SUID binary
neg_suid="${WORK_DIR}/neg-suid"
make_base_sysext_src "${neg_suid}"
mkdir -p "${neg_suid}/usr/bin"
printf 'suid-test\n' > "${neg_suid}/usr/bin/probe"
chmod 4755 "${neg_suid}/usr/bin/probe"
expect_build_failure "SUID binary (4755)" "${neg_suid}" "${WORK_DIR}/out-neg-suid"

# 1c. Group/world-writable file
neg_writable="${WORK_DIR}/neg-writable"
make_base_sysext_src "${neg_writable}"
chmod 0666 "${neg_writable}/usr/lib/firmware/ibitus/nic-test.bin"
expect_build_failure "world-writable file (0666)" "${neg_writable}" "${WORK_DIR}/out-neg-writable"

# 1d. Embedded PEM private key material
neg_key="${WORK_DIR}/neg-key"
make_base_sysext_src "${neg_key}"
openssl genpkey -algorithm Ed25519 -out "${neg_key}/usr/lib/firmware/ibitus/leaked.pem"
chmod 0644 "${neg_key}/usr/lib/firmware/ibitus/leaked.pem"
expect_build_failure "PEM private key material" "${neg_key}" "${WORK_DIR}/out-neg-key"

# 1e. Executable firmware blob
neg_exec_fw="${WORK_DIR}/neg-exec-fw"
make_base_sysext_src "${neg_exec_fw}"
chmod 0755 "${neg_exec_fw}/usr/lib/firmware/ibitus/nic-test.bin"
expect_build_failure "executable firmware blob" "${neg_exec_fw}" "${WORK_DIR}/out-neg-exec-fw"

# 1f. Escaping symlink
neg_sym="${WORK_DIR}/neg-sym"
make_base_sysext_src "${neg_sym}"
ln -s "/etc/passwd" "${neg_sym}/usr/lib/firmware/ibitus/escape-link"
expect_build_failure "escaping symlink" "${neg_sym}" "${WORK_DIR}/out-neg-sym"

# 1g. Unsigned .ko
neg_ko="${WORK_DIR}/neg-ko"
make_base_sysext_src "${neg_ko}"
mkdir -p "${neg_ko}/usr/lib/modules/6.12.121/extra"
printf '\x7fELFunsigned-module-bytes' > "${neg_ko}/usr/lib/modules/6.12.121/extra/test.ko"
chmod 0644 "${neg_ko}/usr/lib/modules/6.12.121/extra/test.ko"
expect_build_failure "unsigned test.ko" "${neg_ko}" "${WORK_DIR}/out-neg-ko"

# 1h. Unsupported .ko compression (.ko.bz2)
neg_ko_bz2="${WORK_DIR}/neg-ko-bz2"
make_base_sysext_src "${neg_ko_bz2}"
mkdir -p "${neg_ko_bz2}/usr/lib/modules/6.12.121/extra"
printf 'BZh9-unsupported' > "${neg_ko_bz2}/usr/lib/modules/6.12.121/extra/test.ko.bz2"
chmod 0644 "${neg_ko_bz2}/usr/lib/modules/6.12.121/extra/test.ko.bz2"
expect_build_failure "unsupported .ko.bz2 compression" "${neg_ko_bz2}" "${WORK_DIR}/out-neg-ko-bz2"

# 1i. Unsafe /tmp root --out-dir and trailing-slash / ancestor symlink bypasses
GOOD_SRC="${WORK_DIR}/good-src"
make_base_sysext_src "${GOOD_SRC}"
expect_build_failure "unsafe --out-dir /tmp" "${GOOD_SRC}" "/tmp"
SYM_DIR="${WORK_DIR}/sym-dir"
ln -s "${GOOD_SRC}" "${SYM_DIR}"
expect_build_failure "trailing-slash symlink --src-dir" "${SYM_DIR}/" "${WORK_DIR}/out-neg-sym-src"
OUT_SYM="${WORK_DIR}/out-sym"
mkdir -p "${WORK_DIR}/real-out"
ln -s "${WORK_DIR}/real-out" "${OUT_SYM}"
expect_build_failure "trailing-slash symlink --out-dir" "${GOOD_SRC}" "${OUT_SYM}/"
expect_build_failure "symlink ancestor --out-dir" "${GOOD_SRC}" "${OUT_SYM}/child"

# 1j. Fake 0x30... .ko CMS payload (without --kernel-cert)
neg_fake_cms="${WORK_DIR}/neg-fake-cms"
make_base_sysext_src "${neg_fake_cms}"
mkdir -p "${neg_fake_cms}/usr/lib/modules/6.12.121/extra"
python3 - "${neg_fake_cms}/usr/lib/modules/6.12.121/extra/fake.ko" <<'PY'
import struct, sys
payload = b"\x7fELF" + b"\x00" * 64
fake_cms = b"\x30\x00" + b"\xaa" * 16
sig_info = struct.pack(">BBBBB3sI", 0, 0, 2, 0, 0, b"\x00\x00\x00", len(fake_cms))
open(sys.argv[1], "wb").write(payload + fake_cms + sig_info + b"~Module signature appended~\n")
PY
chmod 0644 "${neg_fake_cms}/usr/lib/modules/6.12.121/extra/fake.ko"
expect_build_failure "fake 0x30 CMS TLV in .ko" "${neg_fake_cms}" "${WORK_DIR}/out-neg-fake-cms"

# 1k. Disguised ELF ET_REL kernel module without .ko suffix under usr/lib/modules/
neg_et_rel="${WORK_DIR}/neg-et-rel"
make_base_sysext_src "${neg_et_rel}"
mkdir -p "${neg_et_rel}/usr/lib/modules/6.12.121/extra"
python3 - "${neg_et_rel}/usr/lib/modules/6.12.121/extra/disguised.bin" <<'PY'
import struct, sys
hdr = b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + struct.pack("<H", 1) + b"\x00" * 46
open(sys.argv[1], "wb").write(hdr)
PY
chmod 0644 "${neg_et_rel}/usr/lib/modules/6.12.121/extra/disguised.bin"
expect_build_failure "disguised ELF ET_REL kernel module" "${neg_et_rel}" "${WORK_DIR}/out-neg-et-rel"

echo "==> Step 2/5: Deterministic reproducibility and pisasud contract check"
OUT_A="${WORK_DIR}/out-repro-a"
OUT_B="${WORK_DIR}/out-repro-b"

"${BUILD_SYSEXT}" \
    --name nic-firmware \
    --version 0.2.0 \
    --src-dir "${GOOD_SRC}" \
    --out-dir "${OUT_A}" \
    --signing-key "${SYSEXT_KEY}" \
    --key-id e2e-test \
    --source-date-epoch 1765641600

"${BUILD_SYSEXT}" \
    --name nic-firmware \
    --version 0.2.0 \
    --src-dir "${GOOD_SRC}" \
    --out-dir "${OUT_B}" \
    --signing-key "${SYSEXT_KEY}" \
    --key-id e2e-test \
    --source-date-epoch 1765641600

for artifact in nic-firmware.erofs nic-firmware.verity nic-firmware.roothash nic-firmware.sig nic-firmware.raw.sig nic-firmware.manifest.json; do
    sha_a="$(sha256sum "${OUT_A}/${artifact}" | awk '{print $1}')"
    sha_b="$(sha256sum "${OUT_B}/${artifact}" | awk '{print $1}')"
    if [ "${sha_a}" != "${sha_b}" ]; then
        echo "ERROR: reproducibility mismatch for ${artifact}: ${sha_a} != ${sha_b}" >&2
        exit 1
    fi
done
echo "  PASS [reproducibility]: identical SHA-256 across 2 builds for all 6 output artifacts"

# Verify exact compatibility with ibitus-os/crates/pisasud/src/sysext.rs
python3 - "${OUT_A}" "${SYSEXT_PUB}" "${WORK_DIR}" <<'PY'
import base64, hashlib, json, os, struct, subprocess, sys

out_dir, pub_pem, work_dir = sys.argv[1:4]
erofs_path = os.path.join(out_dir, "nic-firmware.erofs")
verity_path = os.path.join(out_dir, "nic-firmware.verity")
roothash_path = os.path.join(out_dir, "nic-firmware.roothash")
sig_json_path = os.path.join(out_dir, "nic-firmware.sig")
raw_sig_path = os.path.join(out_dir, "nic-firmware.raw.sig")
manifest_path = os.path.join(out_dir, "nic-firmware.manifest.json")

with open(erofs_path, "rb") as fh:
    erofs = fh.read()
assert len(erofs) >= 1028 and erofs[1024:1028] == b"\xe2\xe1\xf5\xe0", "missing EROFS superblock magic"

with open(verity_path, "rb") as fh:
    verity = fh.read()
roothash = open(roothash_path, "r", encoding="utf-8").read().strip()
assert len(roothash) == 64 and roothash == roothash.lower(), roothash

# Strict dm-verity v1 superblock + Merkle root parity matching ibitus-os/crates/pisasud/src/sysext.rs
assert 512 <= len(verity) <= 64 * 1024 * 1024, f"invalid verity len {len(verity)}"
assert verity[0:8] == b"verity\x00\x00", "missing dm-verity superblock magic"
version, hash_type = struct.unpack_from("<II", verity, 8)
assert version == 1, f"unexpected dm-verity version {version}"
assert hash_type == 1, f"unexpected dm-verity hash_type {hash_type}"
algo = verity[32:64].split(b"\x00", 1)[0]
assert algo == b"sha256", f"unexpected dm-verity algo {algo!r}"
data_block_size, hash_block_size, data_blocks, salt_size = struct.unpack_from("<IIQH", verity, 64)
assert data_block_size in (512, 1024, 2048, 4096, 8192, 16384, 32768, 65536), data_block_size
assert hash_block_size in (512, 1024, 2048, 4096, 8192, 16384, 32768, 65536), hash_block_size
assert data_blocks >= 1 and data_blocks * data_block_size == len(erofs), (data_blocks, data_block_size, len(erofs))
assert salt_size <= 256, salt_size
assert all(b == 0 for b in verity[82:88]), "non-zero dm-verity pad1"
salt = verity[88 : 88 + salt_size]
assert all(b == 0 for b in verity[88 + salt_size : 344]), "non-zero dm-verity salt pad"
assert all(b == 0 for b in verity[344:512]), "non-zero dm-verity pad2"
if hash_block_size > 512:
    assert len(verity) >= hash_block_size
    assert all(b == 0 for b in verity[512:hash_block_size]), "non-zero dm-verity superblock block tail"

hashes_per_block = hash_block_size // 32
if data_blocks == 1:
    assert len(verity) == hash_block_size, (len(verity), hash_block_size)
    computed_root = hashlib.sha256(salt + erofs).hexdigest()
else:
    level_counts = []
    cur_count = data_blocks
    while cur_count > 1:
        nxt = (cur_count + hashes_per_block - 1) // hashes_per_block
        level_counts.append(nxt)
        cur_count = nxt
    expected_verity_len = (1 + sum(level_counts)) * hash_block_size
    assert len(verity) == expected_verity_len, (len(verity), expected_verity_len)
    level_offsets = [0] * len(level_counts)
    cursor = hash_block_size
    for lvl_idx in range(len(level_counts) - 1, -1, -1):
        level_offsets[lvl_idx] = cursor
        cursor += level_counts[lvl_idx] * hash_block_size

    cur_hashes = [
        hashlib.sha256(salt + erofs[i * data_block_size : (i + 1) * data_block_size]).digest()
        for i in range(data_blocks)
    ]
    for lvl_idx, lvl_blocks in enumerate(level_counts):
        lvl_off = level_offsets[lvl_idx]
        next_hashes = []
        for blk_idx in range(lvl_blocks):
            start = lvl_off + blk_idx * hash_block_size
            stored_blk = verity[start : start + hash_block_size]
            chunk = cur_hashes[blk_idx * hashes_per_block : (blk_idx + 1) * hashes_per_block]
            expected_blk = b"".join(chunk).ljust(hash_block_size, b"\x00")
            assert stored_blk == expected_blk, f"dm-verity level {lvl_idx} block {blk_idx} mismatch"
            next_hashes.append(hashlib.sha256(salt + stored_blk).digest())
        cur_hashes = next_hashes
    assert len(cur_hashes) == 1
    computed_root = cur_hashes[0].hex()
assert computed_root == roothash, f"dm-verity root mismatch: {computed_root} != {roothash}"

sig_doc = json.load(open(sig_json_path, "r", encoding="utf-8"))
assert sig_doc["key_id"] == "e2e-test", sig_doc
sig_bytes = base64.b64decode(sig_doc["signature_b64"], validate=True)
assert len(sig_bytes) == 64
assert sig_bytes == open(raw_sig_path, "rb").read()

manifest = json.load(open(manifest_path, "r", encoding="utf-8"))
assert manifest["schema_version"] == 1
assert manifest["name"] == "nic-firmware"
assert manifest["verity_root_hash"] == roothash
assert manifest["image_sha256"] == hashlib.sha256(erofs).hexdigest()

# Canonical message: b"ibitus-sysext-v1\0" || name || b"\0" || verity_root_hash || b"\0" || raw_32B_sha256
canon = b"ibitus-sysext-v1\x00nic-firmware\x00" + roothash.encode("ascii") + b"\x00" + hashlib.sha256(erofs).digest()
canon_path = os.path.join(work_dir, "verify-canon.bin")
open(canon_path, "wb").write(canon)
subprocess.run(
    ["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", pub_pem, "-in", canon_path, "-sigfile", raw_sig_path],
    check=True,
    stdout=subprocess.DEVNULL,
)

# Negative check: 1-byte tampered EROFS fails Ed25519 signature verification
bad_erofs = bytearray(erofs)
bad_erofs[len(bad_erofs) - 64] ^= 0xFF
bad_canon = b"ibitus-sysext-v1\x00nic-firmware\x00" + roothash.encode("ascii") + b"\x00" + hashlib.sha256(bytes(bad_erofs)).digest()
bad_canon_path = os.path.join(work_dir, "verify-bad-canon.bin")
open(bad_canon_path, "wb").write(bad_canon)
res = subprocess.run(
    ["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", pub_pem, "-in", bad_canon_path, "-sigfile", raw_sig_path],
    capture_output=True,
)
assert res.returncode != 0, "tampered EROFS unexpectedly verified!"
print("  PASS [pisasud contract]: EROFS magic + dm-verity v1 superblock/Merkle root + ibitus-sysext-v1 Ed25519 signature verified (tampered rejected)")
PY

echo "==> Step 3/5: Signed .ko and .ko.zst CMS verification (positive + tampered + wrong-cert negative)"
KMOD_KEY="${WORK_DIR}/keys/kmod.key"
KMOD_CERT="${WORK_DIR}/keys/kmod.pem"
KMOD_CERT_TEXT="${WORK_DIR}/keys/kmod-text.pem"
KMOD_CERT_DER="${WORK_DIR}/keys/kmod.der"
OTHER_KMOD_KEY="${WORK_DIR}/keys/other-kmod.key"
OTHER_KMOD_CERT="${WORK_DIR}/keys/other-kmod.pem"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "${KMOD_KEY}" -out "${KMOD_CERT}" -days 2 -nodes \
    -subj "/CN=ibitus-kmod-signer-e2e" >/dev/null 2>&1
openssl x509 -in "${KMOD_CERT}" -text -out "${KMOD_CERT_TEXT}"
openssl x509 -in "${KMOD_CERT}" -outform DER -out "${KMOD_CERT_DER}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "${OTHER_KMOD_KEY}" -out "${OTHER_KMOD_CERT}" -days 2 -nodes \
    -subj "/CN=untrusted-kmod-signer" >/dev/null 2>&1

KMOD_SRC="${WORK_DIR}/kmod-src"
make_base_sysext_src "${KMOD_SRC}"
mkdir -p "${KMOD_SRC}/usr/lib/modules/6.12.121/extra"

python3 - "${KMOD_SRC}/usr/lib/modules/6.12.121/extra" "${KMOD_KEY}" "${KMOD_CERT}" "${WORK_DIR}" <<'PY'
import os, struct, subprocess, sys
from compression import zstd

mod_dir, kmod_key, kmod_cert, work_dir = sys.argv[1:5]
payload_path = os.path.join(work_dir, "synthetic-mod.bin")
cms_path = os.path.join(work_dir, "synthetic-mod.p7s")

with open(payload_path, "wb") as fh:
    fh.write(b"\x7fELF\x02\x01\x01\x00" + b"\xab" * 512)

subprocess.run(
    [
        "openssl", "cms", "-sign",
        "-in", payload_path,
        "-signer", kmod_cert,
        "-inkey", kmod_key,
        "-outform", "DER",
        "-out", cms_path,
        "-binary", "-md", "sha512", "-nocerts", "-noattr", "-nosmimecap",
    ],
    check=True,
)
payload = open(payload_path, "rb").read()
cms_der = open(cms_path, "rb").read()
# Match Linux scripts/sign-file.c PKEY_ID_PKCS7 (id_type = 2) trailer
sig_info = struct.pack(">BBBBB3sI", 0, 0, 2, 0, 0, b"\x00\x00\x00", len(cms_der))
signed_ko = payload + cms_der + sig_info + b"~Module signature appended~\n"

ko_path = os.path.join(mod_dir, "nic-drv.ko")
kozst_path = os.path.join(mod_dir, "nic-drv-comp.ko.zst")
open(ko_path, "wb").write(signed_ko)
open(kozst_path, "wb").write(zstd.compress(signed_ko))
os.chmod(ko_path, 0o644)
os.chmod(kozst_path, 0o644)
PY

"${BUILD_SYSEXT}" \
    --name nic-kmods \
    --version 0.2.0 \
    --src-dir "${KMOD_SRC}" \
    --out-dir "${WORK_DIR}/out-kmods-pem" \
    --signing-key "${SYSEXT_KEY}" \
    --kernel-cert "${KMOD_CERT}"
echo "  PASS [signed .ko + .ko.zst]: verified with PEM --kernel-cert"

"${BUILD_SYSEXT}" \
    --name nic-kmods \
    --version 0.2.0 \
    --src-dir "${KMOD_SRC}" \
    --out-dir "${WORK_DIR}/out-kmods-der" \
    --signing-key "${SYSEXT_KEY}" \
    --kernel-cert "${KMOD_CERT_DER}"
echo "  PASS [signed .ko + .ko.zst]: verified with DER --kernel-cert"

"${BUILD_SYSEXT}" \
    --name nic-kmods \
    --version 0.2.0 \
    --src-dir "${KMOD_SRC}" \
    --out-dir "${WORK_DIR}/out-kmods-text-pem" \
    --signing-key "${SYSEXT_KEY}" \
    --kernel-cert "${KMOD_CERT_TEXT}"
echo "  PASS [signed .ko + .ko.zst]: verified with openssl x509 -text PEM --kernel-cert"

# Negative: valid signed .ko rejected when --kernel-cert is omitted
expect_build_failure "signed .ko without --kernel-cert" "${KMOD_SRC}" "${WORK_DIR}/out-kmods-no-cert"

# Negative: wrong --kernel-cert rejected
expect_build_failure "untrusted --kernel-cert" "${KMOD_SRC}" "${WORK_DIR}/out-kmods-wrong-cert" --kernel-cert "${OTHER_KMOD_CERT}"

# Negative: 1-byte tampered signed .ko rejected
KMOD_TAMPER="${WORK_DIR}/kmod-tamper"
cp -a "${KMOD_SRC}" "${KMOD_TAMPER}"
python3 - "${KMOD_TAMPER}/usr/lib/modules/6.12.121/extra/nic-drv.ko" <<'PY'
import sys
p = sys.argv[1]
buf = bytearray(open(p, "rb").read())
buf[32] ^= 0xFF
open(p, "wb").write(buf)
PY
expect_build_failure "1-byte tampered signed .ko" "${KMOD_TAMPER}" "${WORK_DIR}/out-kmods-tamper" --kernel-cert "${KMOD_CERT}"

# Negative: valid CMS + trailing garbage covered by sig_len rejected (with and without --kernel-cert)
KMOD_TRAILING="${WORK_DIR}/kmod-trailing"
cp -a "${KMOD_SRC}" "${KMOD_TRAILING}"
rm -f "${KMOD_TRAILING}/usr/lib/modules/6.12.121/extra/nic-drv-comp.ko.zst"
python3 - "${KMOD_TRAILING}/usr/lib/modules/6.12.121/extra/nic-drv.ko" <<'PY'
import struct, sys
p = sys.argv[1]
data = open(p, "rb").read()
magic = b"~Module signature appended~\n"
_algo, _h, _id, _sl, _kl, _pad, sig_len = struct.unpack(">BBBBB3sI", data[-40:-28])
payload_len = len(data) - 40 - sig_len
cms_plus_garbage = data[payload_len : payload_len + sig_len] + b"\xde\xad\xbe\xef"
new_sig_info = struct.pack(">BBBBB3sI", 0, 0, 2, 0, 0, b"\x00\x00\x00", len(cms_plus_garbage))
open(p, "wb").write(data[:payload_len] + cms_plus_garbage + new_sig_info + magic)
PY
expect_build_failure "CMS trailing garbage without --kernel-cert" "${KMOD_TRAILING}" "${WORK_DIR}/out-kmods-trailing-nocert"
expect_build_failure "CMS trailing garbage with --kernel-cert" "${KMOD_TRAILING}" "${WORK_DIR}/out-kmods-trailing-cert" --kernel-cert "${KMOD_CERT}"

echo "==> Step 4/5: Checking QEMU/KVM + OVMF Secure Boot + swtpm availability"
qemu_ready=1
missing_reasons=()
if [ "${SKIP_QEMU}" -eq 1 ]; then
    qemu_ready=0
    missing_reasons+=("--skip-qemu")
fi
for bin_req in qemu-system-x86_64 swtpm musl-gcc sbsign sbattach sbverify sfdisk mkfs.vfat mmd mcopy; do
    if ! command -v "${bin_req}" >/dev/null 2>&1; then
        qemu_ready=0
        missing_reasons+=("missing tool ${bin_req}")
    fi
done
if [ ! -x /usr/bin/ukify ]; then
    qemu_ready=0
    missing_reasons+=("missing /usr/bin/ukify")
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    qemu_ready=0
    missing_reasons+=("/dev/kvm unavailable")
fi
if [ ! -f "${KERNEL_IMG}" ]; then
    qemu_ready=0
    missing_reasons+=("missing kernel ${KERNEL_IMG}")
fi
if [ ! -f "${OVMF_CODE}" ] || [ ! -f "${OVMF_VARS_TEMPLATE}" ]; then
    qemu_ready=0
    missing_reasons+=("missing OVMF Secure Boot firmware")
fi

if [ "${qemu_ready}" -eq 0 ]; then
    if [ "${REQUIRE_QEMU}" -eq 1 ]; then
        echo "ERROR: --require-qemu set, but QEMU/KVM substrate unavailable: ${missing_reasons[*]}" >&2
        exit 1
    fi
    echo "[info] Skipping QEMU/KVM sysext mount step (${missing_reasons[*]})"
    echo "PASS: sysext functional, reproducibility, and signed .ko verification succeeded!"
    exit 0
fi

echo "==> Step 5/5: QEMU/KVM + OVMF Secure Boot + swtpm read-only EROFS + dm-verity sysext E2E"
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
    SNAKEOIL_TMP_KEY="$(mktemp)"
    chmod 600 "${SNAKEOIL_TMP_KEY}"
    openssl pkey -in "${SNAKEOIL_KEY}" -passin pass:snakeoil -out "${SNAKEOIL_TMP_KEY}"
    UEFI_SB_KEY="${SNAKEOIL_TMP_KEY}"
    UEFI_SB_CERT="${SNAKEOIL_CERT}"
fi

# Build static zero-shell guest init verifier that configures dm-verity on /dev/vdb+/dev/vdc (valid)
# and /dev/vdd+/dev/vdc (1-byte tampered), mounts EROFS read-only, verifies payload + EROFS enforcement,
# and verifies tampered data block fails closed with -EIO.
VM_DIR="${WORK_DIR}/vm"
VM_ROOTFS="${VM_DIR}/rootfs"
VM_OUT="${VM_DIR}/out"
TPM_STATE="${VM_DIR}/tmp-swtpm"
SERIAL_LOG="${VM_DIR}/sysext-serial.log"
mkdir -p "${VM_ROOTFS}/usr/libexec/ibitus" "${VM_ROOTFS}/usr/lib/ibitus" \
    "${VM_ROOTFS}/proc" "${VM_ROOTFS}/sys" "${VM_ROOTFS}/dev" "${VM_ROOTFS}/run" "${VM_ROOTFS}/tmp" \
    "${VM_OUT}" "${TPM_STATE}"

cat > "${VM_DIR}/sysext_e2e_init.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#define DM_IOCTL_TYPE 0xfd
#define DM_VERSION_MAJOR 4
#define DM_VERSION_MINOR 0
#define DM_VERSION_PATCHLEVEL 0
#define DM_MAX_TYPE_NAME 16
#define DM_NAME_LEN 128
#define DM_UUID_LEN 129
#define DM_READONLY_FLAG (1U << 0)

struct dm_ioctl_abi {
    uint32_t version[3];
    uint32_t data_size;
    uint32_t data_start;
    uint32_t target_count;
    int32_t open_count;
    uint32_t flags;
    uint32_t event_nr;
    uint32_t padding;
    uint64_t dev;
    char name[DM_NAME_LEN];
    char uuid[DM_UUID_LEN];
    char data[7];
};

struct dm_target_spec_abi {
    uint64_t sector_start;
    uint64_t length;
    int32_t status;
    uint32_t next;
    char target_type[DM_MAX_TYPE_NAME];
};

#define DM_DEV_CREATE _IOWR(DM_IOCTL_TYPE, 3, struct dm_ioctl_abi)
#define DM_DEV_SUSPEND _IOWR(DM_IOCTL_TYPE, 6, struct dm_ioctl_abi)
#define DM_TABLE_LOAD _IOWR(DM_IOCTL_TYPE, 9, struct dm_ioctl_abi)

static unsigned int dm_major(uint64_t dev) {
    return (unsigned int)((dev >> 8) & 0xfffU);
}

static unsigned int dm_minor(uint64_t dev) {
    return (unsigned int)((dev & 0xffU) | ((dev >> 12) & 0xfff00U));
}

static void fail_exit(const char *msg) {
    fprintf(stderr, "SYSEXT_QEMU_FAIL: %s (errno=%d: %s)\n", msg, errno, strerror(errno));
    fflush(stderr);
    sync();
    reboot(RB_POWER_OFF);
    for (;;) {
        sleep(1);
    }
}

static int create_dm_verity_dev(
    int ctrl_fd,
    const char *dm_name,
    const char *blk_node,
    uint64_t num_sectors,
    const char *data_dev,
    const char *hash_dev,
    uint64_t data_blocks,
    const char *root_hash,
    const char *salt
) {
    uint8_t buf[4096];
    struct dm_ioctl_abi *hdr = (struct dm_ioctl_abi *)buf;

    memset(buf, 0, sizeof(buf));
    hdr->version[0] = DM_VERSION_MAJOR;
    hdr->version[1] = DM_VERSION_MINOR;
    hdr->version[2] = DM_VERSION_PATCHLEVEL;
    hdr->data_size = sizeof(struct dm_ioctl_abi);
    hdr->data_start = sizeof(struct dm_ioctl_abi);
    hdr->flags = DM_READONLY_FLAG;
    snprintf(hdr->name, sizeof(hdr->name), "%s", dm_name);
    if (ioctl(ctrl_fd, DM_DEV_CREATE, hdr) != 0) {
        return -1;
    }

    memset(buf, 0, sizeof(buf));
    hdr->version[0] = DM_VERSION_MAJOR;
    hdr->version[1] = DM_VERSION_MINOR;
    hdr->version[2] = DM_VERSION_PATCHLEVEL;
    hdr->data_start = sizeof(struct dm_ioctl_abi);
    hdr->target_count = 1;
    hdr->flags = DM_READONLY_FLAG;
    snprintf(hdr->name, sizeof(hdr->name), "%s", dm_name);

    struct dm_target_spec_abi *spec = (struct dm_target_spec_abi *)(buf + sizeof(struct dm_ioctl_abi));
    spec->sector_start = 0;
    spec->length = num_sectors;
    spec->next = 0;
    snprintf(spec->target_type, sizeof(spec->target_type), "%s", "verity");

    char *params = (char *)(buf + sizeof(struct dm_ioctl_abi) + sizeof(struct dm_target_spec_abi));
    size_t max_params = sizeof(buf) - sizeof(struct dm_ioctl_abi) - sizeof(struct dm_target_spec_abi);
    int n = snprintf(
        params,
        max_params,
        "1 %s %s 4096 4096 %llu 1 sha256 %s %s",
        data_dev,
        hash_dev,
        (unsigned long long)data_blocks,
        root_hash,
        salt
    );
    if (n < 0 || (size_t)n >= max_params) {
        errno = ENAMETOOLONG;
        return -1;
    }
    hdr->data_size = (uint32_t)(sizeof(struct dm_ioctl_abi) + sizeof(struct dm_target_spec_abi) + (size_t)n + 1);
    if (ioctl(ctrl_fd, DM_TABLE_LOAD, hdr) != 0) {
        return -1;
    }

    memset(buf, 0, sizeof(buf));
    hdr->version[0] = DM_VERSION_MAJOR;
    hdr->version[1] = DM_VERSION_MINOR;
    hdr->version[2] = DM_VERSION_PATCHLEVEL;
    hdr->data_size = sizeof(struct dm_ioctl_abi);
    hdr->data_start = sizeof(struct dm_ioctl_abi);
    hdr->flags = DM_READONLY_FLAG;
    snprintf(hdr->name, sizeof(hdr->name), "%s", dm_name);
    if (ioctl(ctrl_fd, DM_DEV_SUSPEND, hdr) != 0) {
        return -1;
    }

    unlink(blk_node);
    if (mknod(blk_node, S_IFBLK | 0600, makedev(dm_major(hdr->dev), dm_minor(hdr->dev))) != 0) {
        return -1;
    }
    return 0;
}

static uint64_t fnv1a_step(uint64_t h, const uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)buf[i];
        h *= 1099511628211ULL;
    }
    return h;
}

int main(void) {
    mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID | MS_NOEXEC, NULL);
    mkdir("/tmp", 0755);
    if (mount("tmpfs", "/tmp", "tmpfs", MS_NOSUID | MS_NODEV, "size=16m") != 0) {
        fail_exit("mount tmpfs /tmp");
    }

    FILE *f = fopen("/usr/lib/ibitus/sysext-test.env", "r");
    if (!f) {
        fail_exit("open /usr/lib/ibitus/sysext-test.env");
    }
    uint64_t data_blocks = 0, num_sectors = 0, expected_fw_size = 0, expected_fnv = 0;
    char root_hash[512] = {0};
    char salt[512] = {0};
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl) *nl = '\0';
        if (strncmp(line, "DATA_BLOCKS=", 12) == 0) data_blocks = strtoull(line + 12, NULL, 10);
        else if (strncmp(line, "NUM_SECTORS=", 12) == 0) num_sectors = strtoull(line + 12, NULL, 10);
        else if (strncmp(line, "ROOT_HASH=", 10) == 0) snprintf(root_hash, sizeof(root_hash), "%.64s", line + 10);
        else if (strncmp(line, "SALT=", 5) == 0) snprintf(salt, sizeof(salt), "%.64s", line + 5);
        else if (strncmp(line, "FW_SIZE=", 8) == 0) expected_fw_size = strtoull(line + 8, NULL, 10);
        else if (strncmp(line, "FW_FNV64=", 9) == 0) expected_fnv = strtoull(line + 9, NULL, 16);
    }
    fclose(f);
    if (data_blocks == 0 || num_sectors == 0 || strlen(root_hash) != 64 || strlen(salt) != 64) {
        fail_exit("invalid sysext-test.env metadata");
    }

    int ctrl_fd = -1;
    for (int i = 0; i < 50; i++) {
        ctrl_fd = open("/dev/mapper/control", O_RDWR);
        if (ctrl_fd >= 0) break;
        usleep(50000);
    }
    if (ctrl_fd < 0) {
        fail_exit("open /dev/mapper/control");
    }

    for (int i = 0; i < 50; i++) {
        if (access("/dev/vdb", F_OK) == 0 && access("/dev/vdc", F_OK) == 0 && access("/dev/vdd", F_OK) == 0) {
            break;
        }
        usleep(50000);
    }

    if (create_dm_verity_dev(
            ctrl_fd, "sysext-good", "/dev/dm-sysext-good",
            num_sectors, "/dev/vdb", "/dev/vdc", data_blocks, root_hash, salt) != 0) {
        fail_exit("create dm-verity sysext-good");
    }
    mkdir("/tmp/mnt-good", 0755);
    if (mount("/dev/dm-sysext-good", "/tmp/mnt-good", "erofs", MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0) {
        fail_exit("mount erofs sysext-good");
    }

    int fw_fd = open("/tmp/mnt-good/usr/lib/firmware/ibitus/nic-test.bin", O_RDONLY);
    if (fw_fd < 0) {
        fail_exit("open firmware inside mounted sysext-good");
    }
    uint64_t total = 0;
    uint64_t fnv = 14695981039346656037ULL;
    uint8_t rbuf[4096];
    ssize_t nr;
    while ((nr = read(fw_fd, rbuf, sizeof(rbuf))) > 0) {
        total += (uint64_t)nr;
        fnv = fnv1a_step(fnv, rbuf, (size_t)nr);
    }
    close(fw_fd);
    if (nr < 0 || total != expected_fw_size || fnv != expected_fnv) {
        fail_exit("firmware payload integrity mismatch inside sysext-good");
    }
    printf("SYSEXT_QEMU_GOOD_VERITY_EROFS_MOUNT_OK\n");

    int wr_fd = open("/tmp/mnt-good/usr/lib/firmware/ibitus/nic-test.bin", O_WRONLY);
    if (wr_fd >= 0 || errno != EROFS) {
        if (wr_fd >= 0) close(wr_fd);
        fail_exit("expected EROFS write rejection on read-only sysext mount");
    }
    printf("SYSEXT_QEMU_GOOD_READONLY_ENFORCED\n");

    if (create_dm_verity_dev(
            ctrl_fd, "sysext-bad", "/dev/dm-sysext-bad",
            num_sectors, "/dev/vdd", "/dev/vdc", data_blocks, root_hash, salt) != 0) {
        fail_exit("create dm-verity sysext-bad");
    }
    mkdir("/tmp/mnt-bad", 0755);
    int bad_rejected = 0;
    if (mount("/dev/dm-sysext-bad", "/tmp/mnt-bad", "erofs", MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0) {
        bad_rejected = 1;
    } else {
        int bad_fd = open("/tmp/mnt-bad/usr/lib/firmware/ibitus/nic-test.bin", O_RDONLY);
        if (bad_fd < 0) {
            bad_rejected = 1;
        } else {
            while ((nr = read(bad_fd, rbuf, sizeof(rbuf))) > 0) {}
            if (nr < 0) {
                bad_rejected = 1;
            }
            close(bad_fd);
        }
    }
    if (!bad_rejected) {
        fail_exit("tampered sysext unexpectedly succeeded without dm-verity rejection");
    }
    printf("SYSEXT_QEMU_TAMPERED_DM_VERITY_REJECTED_EIO\n");
    printf("SYSEXT_QEMU_E2E_PASS\n");
    fflush(stdout);
    close(ctrl_fd);
    sync();
    reboot(RB_POWER_OFF);
    return 0;
}
EOF

musl-gcc -Wall -Wextra -Werror -static -pie -Os "${VM_DIR}/sysext_e2e_init.c" -o "${VM_ROOTFS}/usr/libexec/ibitus/ipisd"
chmod 0755 "${VM_ROOTFS}/usr/libexec/ibitus/ipisd"

python3 - "${OUT_A}/nic-firmware.verity.env" "${GOOD_SRC}/usr/lib/firmware/ibitus/nic-test.bin" "${VM_ROOTFS}/usr/lib/ibitus/sysext-test.env" <<'PY'
import sys

verity_env, fw_path, out_env = sys.argv[1:4]
fw = open(fw_path, "rb").read()
h = 14695981039346656037
for b in fw:
    h ^= b
    h = (h * 1099511628211) & 0xFFFFFFFFFFFFFFFF
base = open(verity_env, "r", encoding="utf-8").read().strip()
with open(out_env, "w", encoding="utf-8") as fh:
    fh.write(f"{base}\nFW_SIZE={len(fw)}\nFW_FNV64={h:016x}\n")
PY
chmod 0644 "${VM_ROOTFS}/usr/lib/ibitus/sysext-test.env"
chmod -R go-w "${VM_ROOTFS}"

"${SCRIPT_DIR}/build-erofs-verity.sh" --allow-minimal-rootfs --rootfs-dir "${VM_ROOTFS}" --out-dir "${VM_OUT}" >/dev/null
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${VM_OUT}/ibitus-rootfs.erofs" \
    --verity "${VM_OUT}/ibitus-rootfs.verity" \
    --verity-env "${VM_OUT}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 loglevel=6" \
    --out-dir "${VM_OUT}" >/dev/null

# Create a 1-byte tampered copy of nic-firmware.erofs (preserving superblock, corrupting data block).
TAMPERED_EROFS="${VM_DIR}/nic-firmware-tampered.erofs"
cp -f "${OUT_A}/nic-firmware.erofs" "${TAMPERED_EROFS}"
python3 - "${TAMPERED_EROFS}" <<'PY'
import sys

p = sys.argv[1]
buf = bytearray(open(p, "rb").read())
target = len(buf) - 128 if len(buf) >= 8192 else len(buf) - 32
buf[target] ^= 0xFF
open(p, "wb").write(bytes(buf))
PY

cp -f "${OVMF_VARS_TEMPLATE}" "${TPM_STATE}/OVMF_VARS.fd"
chmod u+w "${TPM_STATE}/OVMF_VARS.fd"

TPM_SOCK="${TPM_STATE}/swtpm-sock"
swtpm socket --tpm2 --tpmstate "dir=${TPM_STATE}" --ctrl "type=unixio,path=${TPM_SOCK},terminate" --pid "file=${TPM_STATE}/swtpm.pid" --daemon
swtpm_ready=0
for _ in $(seq 1 100); do
    if [ -S "${TPM_SOCK}" ]; then
        swtpm_ready=1
        break
    fi
    sleep 0.05
done
if [ "${swtpm_ready}" -ne 1 ]; then
    echo "ERROR: swtpm failed to create control socket at '${TPM_SOCK}'" >&2
    exit 1
fi

qemu-system-x86_64 \
    -machine "q35,smm=on,accel=kvm" \
    -cpu host \
    -smp 2 \
    -m 1024 \
    -nographic \
    -no-reboot \
    -rtc base=utc \
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=raw,file=${TPM_STATE}/OVMF_VARS.fd" \
    -drive "if=virtio,format=raw,file=${VM_OUT}/ibitus-disk.img" \
    -drive "if=virtio,format=raw,readonly=on,file=${OUT_A}/nic-firmware.erofs" \
    -drive "if=virtio,format=raw,readonly=on,file=${OUT_A}/nic-firmware.verity" \
    -drive "if=virtio,format=raw,readonly=on,file=${TAMPERED_EROFS}" \
    -device virtio-rng-pci \
    -chardev "socket,id=chrtpm,path=${TPM_SOCK}" \
    -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
    -device "tpm-crb,tpmdev=tpm0" \
    >"${SERIAL_LOG}" 2>&1 &
QEMU_PID=$!

deadline="$(python3 -c 'import sys, time; print(time.monotonic() + float(sys.argv[1]))' "${BOOT_TIMEOUT_SECS}")"
while kill -0 "${QEMU_PID}" 2>/dev/null; do
    if python3 -c 'import sys, time; sys.exit(0 if time.monotonic() < float(sys.argv[1]) else 1)' "${deadline}"; then
        sleep 0.2
    else
        echo "ERROR: QEMU sysext E2E timed out after ${BOOT_TIMEOUT_SECS}s. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done
wait "${QEMU_PID}" || true
QEMU_PID=""
stop_pid_file "${TPM_STATE}/swtpm.pid"

for marker in \
    "SYSEXT_QEMU_GOOD_VERITY_EROFS_MOUNT_OK" \
    "SYSEXT_QEMU_GOOD_READONLY_ENFORCED" \
    "SYSEXT_QEMU_TAMPERED_DM_VERITY_REJECTED_EIO" \
    "SYSEXT_QEMU_E2E_PASS"; do
    if ! grep -Fq "${marker}" "${SERIAL_LOG}"; then
        echo "ERROR: missing expected QEMU sysext marker '${marker}' in ${SERIAL_LOG}:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done
if grep -Fq "Kernel panic" "${SERIAL_LOG}" || grep -Fq "SYSEXT_QEMU_FAIL" "${SERIAL_LOG}"; then
    echo "ERROR: QEMU guest failure or Kernel panic in ${SERIAL_LOG}:" >&2
    cat "${SERIAL_LOG}" >&2 || true
    exit 1
fi

echo "  PASS [QEMU/KVM + OVMF Secure Boot + swtpm]: signed sysext mounted RO via EROFS+dm-verity and 1-byte tampered copy rejected fail-closed!"
echo "PASS: Full sysext E2E verification succeeded!"
