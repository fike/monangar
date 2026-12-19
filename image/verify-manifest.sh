#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KCONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp.config"
CMDLINE="${REPO_ROOT}/kernel/cmdline.txt"
SFDISK="${REPO_ROOT}/image/partitions-ab.sfdisk"
MANIFEST="${REPO_ROOT}/image/rootfs-manifest.toml"
PINNED_SHA="${REPO_ROOT}/kernel/linux-6.12.sha256"
KEYRING="${REPO_ROOT}/kernel/keys/kernel-org-autosigner.gpg"

if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required for strict manifest verification" >&2
    exit 1
fi

python3 - "${KCONFIG}" "${CMDLINE}" "${SFDISK}" "${MANIFEST}" "${PINNED_SHA}" "${KEYRING}" <<'PY'
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

kconfig_path, cmdline_path, sfdisk_path, manifest_path, sha_path, keyring_path = sys.argv[1:7]
failures = []


def fail(scope: str, msg: str) -> None:
    failures.append(f"FAIL [{scope}]: {msg}")


# 1. Kernel supply-chain pinning files
if not os.path.isfile(sha_path) or os.path.getsize(sha_path) == 0:
    fail("kernel-supply-chain", f"missing or empty {sha_path}")
else:
    sha_lines = [
        ln.strip()
        for ln in open(sha_path, "r", encoding="utf-8")
        if ln.strip() and not ln.lstrip().startswith("#")
    ]
    if not sha_lines or not any(re.match(r"^[0-9a-f]{64}\s+linux-[0-9.]+\.tar\.xz$", ln) for ln in sha_lines):
        fail("kernel-supply-chain", f"no valid pinned SHA-256 entry in {sha_path}")

EXPECTED_KERNEL_GPG_FPR = "B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1"
if not os.path.isfile(keyring_path) or os.path.getsize(keyring_path) == 0:
    fail("kernel-supply-chain", f"missing or empty kernel.org keyring at {keyring_path}")
elif shutil.which("gpg") is None:
    fail("kernel-supply-chain", "gpg is required to verify kernel-org-autosigner.gpg fingerprint")
else:
    with tempfile.TemporaryDirectory(prefix="ibitus-gpg-") as gpghome:
        os.chmod(gpghome, 0o700)
        res = subprocess.run(
            ["gpg", "--homedir", gpghome, "--batch", "--show-keys", "--with-colons", keyring_path],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            fail("kernel-supply-chain", f"gpg failed reading {keyring_path}: {res.stderr.strip()}")
        else:
            fprs = [
                parts[9]
                for ln in res.stdout.splitlines()
                if ln.startswith("fpr:")
                for parts in [ln.split(":")]
                if len(parts) > 9
            ]
            if EXPECTED_KERNEL_GPG_FPR not in fprs:
                fail(
                    "kernel-supply-chain",
                    f"expected kernel.org fingerprint {EXPECTED_KERNEL_GPG_FPR}, found {fprs}",
                )

# 2. Strict KSPP Kconfig parsing (no substring or comment spoofing)
print(f"==> Verifying KSPP kernel fragment ({kconfig_path})")
kconfig_lines = set()
kconfig_map = {}
with open(kconfig_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line:
            continue
        kconfig_lines.add(line)
        if line.startswith("# ") and line.endswith(" is not set"):
            sym = line[2:-11]
            kconfig_map[sym] = "n"
        elif line.startswith("CONFIG_") and "=" in line:
            sym, val = line.split("=", 1)
            kconfig_map[sym] = val

required_kconfig_lines = [
    "CONFIG_EXPERT=y",
    "CONFIG_SECURITY=y",
    "CONFIG_SECURITY_LOCKDOWN_LSM=y",
    "CONFIG_SECURITY_LOCKDOWN_LSM_EARLY=y",
    "CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y",
    "CONFIG_SECURITY_LANDLOCK=y",
    "CONFIG_SECURITY_YAMA=y",
    "CONFIG_BPF_LSM=y",
    "CONFIG_BPF_SYSCALL=y",
    "CONFIG_CGROUP_BPF=y",
    "CONFIG_CFS_BANDWIDTH=y",
    "CONFIG_FUSE_FS=y",
    "CONFIG_VSOCKETS=y",
    "CONFIG_EFIVAR_FS=y",
    "CONFIG_SLAB_FREELIST_HARDENED=y",
    "CONFIG_SLAB_FREELIST_RANDOM=y",
    "CONFIG_RANDOM_KMALLOC_CACHES=y",
    "CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT=y",
    "CONFIG_ZERO_CALL_USED_REGS=y",
    "CONFIG_DEFAULT_MMAP_MIN_ADDR=65536",
    "CONFIG_LEGACY_VSYSCALL_NONE=y",
    "CONFIG_MITIGATION_PAGE_TABLE_ISOLATION=y",
    "CONFIG_EROFS_FS=y",
    "CONFIG_EROFS_FS_ZIP=y",
    "CONFIG_EROFS_FS_ZIP_ZSTD=y",
    "CONFIG_DM_VERITY=y",
    "CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG=y",
    "CONFIG_DM_CRYPT=y",
    "CONFIG_EXT4_FS=y",
    "CONFIG_TCG_TPM=y",
    "CONFIG_KVM=y",
    "CONFIG_VIRTIO_FS=y",
    "CONFIG_VIRTIO_VSOCKETS=y",
    "CONFIG_WIREGUARD=y",
    "# CONFIG_MODULES is not set",
    "# CONFIG_VT is not set",
    "# CONFIG_MAGIC_SYSRQ is not set",
    "# CONFIG_KEXEC is not set",
    "# CONFIG_KEXEC_FILE is not set",
    "# CONFIG_HIBERNATION is not set",
    "# CONFIG_DEVMEM is not set",
    "# CONFIG_PROC_KCORE is not set",
    "# CONFIG_BLK_DEV_IO_TRACE is not set",
    "# CONFIG_DEBUG_FS is not set",
    "# CONFIG_IP_PNP_DHCP is not set",
    "# CONFIG_NFS_FS is not set",
    "# CONFIG_USB_SUPPORT is not set",
    "# CONFIG_CGROUP_CPUACCT is not set",
    "# CONFIG_LEGACY_VSYSCALL_XONLY is not set",
]
for req_line in required_kconfig_lines:
    if req_line not in kconfig_lines:
        fail("kernel-required", f"missing exact directive '{req_line}' in {kconfig_path}")

forbidden_enabled = [
    "CONFIG_DRM",
    "CONFIG_SOUND",
    "CONFIG_SND",
    "CONFIG_BT",
    "CONFIG_WLAN",
    "CONFIG_WIRELESS",
    "CONFIG_FB",
    "CONFIG_VT",
    "CONFIG_CGROUP_V1",
    "CONFIG_MODULES",
    "CONFIG_MAGIC_SYSRQ",
    "CONFIG_KEXEC",
    "CONFIG_KEXEC_FILE",
    "CONFIG_HIBERNATION",
    "CONFIG_DEVMEM",
    "CONFIG_PROC_KCORE",
    "CONFIG_DEBUG_FS",
    "CONFIG_IP_PNP_DHCP",
    "CONFIG_NFS_FS",
    "CONFIG_SUNRPC",
    "CONFIG_USB_SUPPORT",
    "CONFIG_CGROUP_CPUACCT",
    "CONFIG_LEGACY_VSYSCALL_XONLY",
]
for sym in forbidden_enabled:
    val = kconfig_map.get(sym)
    if val not in (None, "n"):
        fail("kernel-forbidden", f"forbidden option '{sym}={val}' present in {kconfig_path}")

# 3. Exact token check for immutable UKI cmdline
print(f"==> Verifying immutable UKI cmdline ({cmdline_path})")
cmd_tokens = set()
with open(cmdline_path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        cmd_tokens.update(line.split())

for tok in (
    "quiet",
    "lockdown=integrity",
    "lsm=landlock,lockdown,yama,bpf",
    "sysctl.kernel.io_uring_disabled=2",
    "cgroup_no_v1=all",
    "page_alloc.shuffle=1",
    "vsyscall=none",
    "ro",
):
    if tok not in cmd_tokens:
        fail("cmdline-required", f"missing exact token '{tok}' in {cmdline_path}")

# 4. Deterministic A/B GPT partitions with fixed disk & partition UUIDs
print(f"==> Verifying A/B GPT partition layout ({sfdisk_path})")
uuid_re = r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
sfdisk_lines = [
    ln.strip()
    for ln in open(sfdisk_path, "r", encoding="utf-8")
    if ln.strip() and not ln.lstrip().startswith("#")
]
if "label: gpt" not in sfdisk_lines:
    fail("partition-required", f"missing 'label: gpt' in {sfdisk_path}")
if not any(re.match(rf"^label-id:\s*{uuid_re}$", ln) for ln in sfdisk_lines):
    fail("partition-required", f"missing fixed GPT 'label-id:' UUID in {sfdisk_path}")

for label in ("ESP", "root-a", "verity-a", "root-b", "verity-b", "state"):
    matching = [ln for ln in sfdisk_lines if f'name="{label}"' in ln]
    if len(matching) != 1:
        fail("partition-required", f"expected exactly 1 partition named '{label}' in {sfdisk_path}")
    elif not re.search(rf"\buuid={uuid_re}\b", matching[0]):
        fail("partition-required", f"partition '{label}' missing fixed deterministic uuid= in {sfdisk_path}")

# 5. Structured TOML parsing of rootfs-manifest.toml
print(f"==> Verifying rootfs manifest ({manifest_path})")
with open(manifest_path, "rb") as fh:
    manifest = tomllib.load(fh)

if manifest.get("schema_version") != 1:
    fail("manifest-required", f"unexpected schema_version={manifest.get('schema_version')!r}")
img = manifest.get("image", {})
for key, expected in (
    ("filesystem", "erofs"),
    ("compression", "zstd"),
    ("block_size_bytes", 4096),
    ("dm_verity", True),
    ("uki_boot", True),
    ("ab_slots", True),
    ("forbid_suid_sgid", True),
):
    if img.get(key) != expected:
        fail("manifest-required", f"image.{key} must be {expected!r}, got {img.get(key)!r}")
if not isinstance(img.get("default_source_date_epoch"), int) or img["default_source_date_epoch"] <= 0:
    fail("manifest-required", "image.default_source_date_epoch must be a positive integer")

trust = manifest.get("trust", {})
trust_keys = trust.get("bottom_turtle_keys", [])
if not isinstance(trust_keys, list) or not trust_keys:
    fail("manifest-required", "trust.bottom_turtle_keys must be non-empty")
else:
    for tk in trust_keys:
        if not isinstance(tk, str) or not tk.startswith("/usr/lib/ibitus/trust/"):
            fail("manifest-required", f"trust key '{tk}' must reside under /usr/lib/ibitus/trust/")

sys_cotes = manifest.get("system_cotes", {})
if sys_cotes.get("pid1") != "/usr/libexec/ibitus/ipisd":
    fail("manifest-required", "system_cotes.pid1 must be /usr/libexec/ibitus/ipisd")
if not isinstance(sys_cotes.get("daemons"), list) or not sys_cotes["daemons"]:
    fail("manifest-required", "system_cotes.daemons must be non-empty")

forbidden_paths = set(manifest.get("policy", {}).get("forbidden_paths", []))
for required_forbid in ("/bin/sh", "/usr/sbin/sshd", "/usr/bin/sudo", "/etc/passwd"):
    if required_forbid not in forbidden_paths:
        fail("manifest-required", f"policy.forbidden_paths missing '{required_forbid}'")

if failures:
    for item in failures:
        print(item, file=sys.stderr)
    print(f"Manifest verification FAILED with {len(failures)} error(s).", file=sys.stderr)
    raise SystemExit(1)

print("PASS: All kernel KSPP, supply-chain pinning, cmdline, GPT UUID, and rootfs manifest checks succeeded.")
PY
