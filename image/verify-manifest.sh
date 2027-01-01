#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KCONFIG="${REPO_ROOT}/kernel/linux-6.12-kspp.config"
KCONFIG_MOD="${REPO_ROOT}/kernel/linux-6.12-kspp-signed-modules.config"
CMDLINE="${REPO_ROOT}/kernel/cmdline.txt"
SFDISK="${REPO_ROOT}/image/partitions-ab.sfdisk"
MANIFEST="${REPO_ROOT}/image/rootfs-manifest.toml"
PINNED_SHA="${REPO_ROOT}/kernel/linux-6.12.sha256"
NTPD_SHA="${REPO_ROOT}/image/ntpd-rs.sha256"
KEYRING="${REPO_ROOT}/kernel/keys/kernel-org-autosigner.gpg"

if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required for strict manifest verification" >&2
    exit 1
fi

python3 - "${KCONFIG}" "${KCONFIG_MOD}" "${CMDLINE}" "${SFDISK}" "${MANIFEST}" "${PINNED_SHA}" "${NTPD_SHA}" "${KEYRING}" <<'PY'
import hashlib
import os
import re
import sys
import tomllib

kconfig_path, kconfig_mod_path, cmdline_path, sfdisk_path, manifest_path, sha_path, ntpd_sha_path, keyring_path = sys.argv[1:9]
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

if not os.path.isfile(ntpd_sha_path) or os.path.getsize(ntpd_sha_path) == 0:
    fail("ntpd-supply-chain", f"missing or empty {ntpd_sha_path}")
else:
    ntpd_lines = [
        ln.strip()
        for ln in open(ntpd_sha_path, "r", encoding="utf-8")
        if ln.strip() and not ln.lstrip().startswith("#")
    ]
    if not ntpd_lines or not any(re.match(r"^[0-9a-f]{64}\s+ntpd-rs-[0-9.]+\.tar\.gz$", ln) for ln in ntpd_lines):
        fail("ntpd-supply-chain", f"no valid pinned SHA-256 entry in {ntpd_sha_path}")

EXPECTED_KERNEL_GPG_FPR = "B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1"


def parse_openpgp_v4_fingerprints(blob: bytes) -> list[str]:
    pos = 0
    end = len(blob)
    fprs: list[str] = []
    while pos < end:
        hdr = blob[pos]
        if not (hdr & 0x80):
            raise ValueError(f"invalid OpenPGP packet header 0x{hdr:02x} at offset {pos}")
        pos += 1
        if hdr & 0x40:
            tag = hdr & 0x3F
            if pos >= end:
                raise ValueError("truncated OpenPGP new-format length")
            first = blob[pos]
            pos += 1
            if first < 192:
                plen = first
            elif first < 224:
                if pos >= end:
                    raise ValueError("truncated OpenPGP 2-octet length")
                plen = ((first - 192) << 8) + blob[pos] + 192
                pos += 1
            elif first == 255:
                if pos + 4 > end:
                    raise ValueError("truncated OpenPGP 5-octet length")
                plen = int.from_bytes(blob[pos : pos + 4], "big")
                pos += 4
            else:
                raise ValueError("unsupported OpenPGP partial body length")
        else:
            tag = (hdr >> 2) & 0x0F
            ltype = hdr & 0x03
            if ltype == 0:
                if pos >= end:
                    raise ValueError("truncated OpenPGP 1-octet length")
                plen = blob[pos]
                pos += 1
            elif ltype == 1:
                if pos + 2 > end:
                    raise ValueError("truncated OpenPGP 2-octet length")
                plen = int.from_bytes(blob[pos : pos + 2], "big")
                pos += 2
            elif ltype == 2:
                if pos + 4 > end:
                    raise ValueError("truncated OpenPGP 4-octet length")
                plen = int.from_bytes(blob[pos : pos + 4], "big")
                pos += 4
            else:
                plen = end - pos
        if pos + plen > end:
            raise ValueError(f"truncated OpenPGP packet body (need {plen} bytes at {pos})")
        body = blob[pos : pos + plen]
        pos += plen
        if tag in (6, 14) and body and body[0] == 4:
            digest = hashlib.sha1(b"\x99" + len(body).to_bytes(2, "big") + body).hexdigest().upper()
            fprs.append(digest)
    return fprs


if not os.path.isfile(keyring_path) or os.path.getsize(keyring_path) == 0:
    fail("kernel-supply-chain", f"missing or empty kernel.org keyring at {keyring_path}")
else:
    try:
        with open(keyring_path, "rb") as kf:
            fprs = parse_openpgp_v4_fingerprints(kf.read())
        if EXPECTED_KERNEL_GPG_FPR not in fprs:
            fail(
                "kernel-supply-chain",
                f"expected kernel.org fingerprint {EXPECTED_KERNEL_GPG_FPR}, found {fprs}",
            )
    except (OSError, ValueError) as exc:
        fail("kernel-supply-chain", f"failed parsing OpenPGP keyring {keyring_path}: {exc}")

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
    "CONFIG_SECURITY_DMESG_RESTRICT=y",
    "CONFIG_STATIC_USERMODEHELPER=y",
    'CONFIG_STATIC_USERMODEHELPER_PATH=""',
    "CONFIG_BPF_LSM=y",
    "CONFIG_BPF_SYSCALL=y",
    "CONFIG_CGROUP_BPF=y",
    "CONFIG_CFS_BANDWIDTH=y",
    "CONFIG_FUSE_FS=y",
    "CONFIG_VSOCKETS=y",
    "CONFIG_EFIVAR_FS=y",
    "CONFIG_DMI_SYSFS=y",
    "CONFIG_SLAB_FREELIST_HARDENED=y",
    "CONFIG_SLAB_FREELIST_RANDOM=y",
    "# CONFIG_SLAB_MERGE_DEFAULT is not set",
    "CONFIG_BUG_ON_DATA_CORRUPTION=y",
    "CONFIG_LIST_HARDENED=y",
    "CONFIG_SCHED_STACK_END_CHECK=y",
    "CONFIG_RANDOM_KMALLOC_CACHES=y",
    "CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT=y",
    "CONFIG_ZERO_CALL_USED_REGS=y",
    "CONFIG_DEFAULT_MMAP_MIN_ADDR=65536",
    "CONFIG_LEGACY_VSYSCALL_NONE=y",
    "CONFIG_MITIGATION_PAGE_TABLE_ISOLATION=y",
    "CONFIG_MITIGATION_SLS=y",
    "CONFIG_PANIC_ON_OOPS=y",
    "CONFIG_PANIC_TIMEOUT=10",
    "CONFIG_IOMMU_DEFAULT_DMA_STRICT=y",
    "CONFIG_EROFS_FS=y",
    "CONFIG_EROFS_FS_ZIP=y",
    "CONFIG_EROFS_FS_ZIP_ZSTD=y",
    "CONFIG_DM_VERITY=y",
    "CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG=y",
    "CONFIG_DM_CRYPT=y",
    "CONFIG_DM_INTEGRITY=y",
    "CONFIG_BLK_DEV_NVME=y",
    "CONFIG_EXT4_FS=y",
    "CONFIG_TCG_TPM=y",
    "CONFIG_PSTORE=y",
    "CONFIG_PSTORE_RAM=y",
    "# CONFIG_EFI_VARS_PSTORE is not set",
    "CONFIG_INIT_STACK_ALL_ZERO=y",
    "CONFIG_BLK_DEV_LOOP=y",
    "# CONFIG_EARLY_PRINTK_DBGP is not set",
    "# CONFIG_COREDUMP is not set",
    "# CONFIG_KALLSYMS_ALL is not set",
    "CONFIG_WATCHDOG=y",
    "CONFIG_WATCHDOG_CORE=y",
    "CONFIG_SOFT_WATCHDOG=y",
    "CONFIG_I6300ESB_WDT=y",
    "CONFIG_WDAT_WDT=y",
    "CONFIG_ITCO_WDT=y",
    "CONFIG_SP5100_TCO=y",
    "CONFIG_RAS=y",
    "CONFIG_EDAC=y",
    "CONFIG_EDAC_DECODE_MCE=y",
    "CONFIG_CRYPTO_AES=y",
    "CONFIG_CRYPTO_AES_NI_INTEL=y",
    "CONFIG_CRYPTO_XTS=y",
    "CONFIG_CRYPTO_SHA512=y",
    "CONFIG_CRYPTO_USER_API=y",
    "CONFIG_CRYPTO_USER_API_HASH=y",
    "CONFIG_CRYPTO_USER_API_SKCIPHER=y",
    "CONFIG_KEYS=y",
    "CONFIG_TRUSTED_KEYS=y",
    "CONFIG_TRUSTED_KEYS_TPM=y",
    "CONFIG_OVERLAY_FS=y",
    "CONFIG_TMPFS_XATTR=y",
    "CONFIG_TMPFS_POSIX_ACL=y",
    "CONFIG_PSI=y",
    "CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y",
    "CONFIG_DEBUG_INFO_BTF=y",
    "CONFIG_NET_CLS_BPF=y",
    "CONFIG_NET_ACT_BPF=y",
    "CONFIG_NET_SCH_INGRESS=y",
    "CONFIG_NET_CLS_ACT=y",
    "CONFIG_BPF_STREAM_PARSER=y",
    "CONFIG_XDP_SOCKETS=y",
    "CONFIG_VETH=y",
    "CONFIG_BRIDGE=y",
    "CONFIG_VLAN_8021Q=y",
    "CONFIG_VXLAN=y",
    "CONFIG_GENEVE=y",
    "CONFIG_BONDING=y",
    "CONFIG_IP_MULTIPLE_TABLES=y",
    "CONFIG_IPV6_MULTIPLE_TABLES=y",
    "CONFIG_NET_L3_MASTER_DEV=y",
    "CONFIG_NET_VRF=y",
    "CONFIG_NETFILTER=y",
    "CONFIG_NF_TABLES=y",
    "CONFIG_NF_TABLES_INET=y",
    "CONFIG_NF_CONNTRACK=y",
    "CONFIG_NF_NAT=y",
    "CONFIG_NFT_CT=y",
    "CONFIG_NFT_NAT=y",
    "CONFIG_NFT_MASQ=y",
    "CONFIG_NVME_MULTIPATH=y",
    "CONFIG_SCSI=y",
    "CONFIG_SCSI_LOWLEVEL=y",
    "CONFIG_SCSI_VIRTIO=y",
    "CONFIG_BLK_DEV_SD=y",
    "CONFIG_XFS_FS=y",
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
    "# CONFIG_MEMCG_V1 is not set",
    "# CONFIG_CPUSETS_V1 is not set",
    "# CONFIG_CGROUP_DEBUG is not set",
    "# CONFIG_CGROUP_DEVICE is not set",
    "# CONFIG_CGROUP_NET_CLASSID is not set",
    "# CONFIG_NET_CLS_CGROUP is not set",
    "# CONFIG_CGROUP_NET_PRIO is not set",
    "# CONFIG_IA32_EMULATION is not set",
    "# CONFIG_9P_FS is not set",
    "# CONFIG_NET_9P is not set",
    "# CONFIG_SECURITY_SELINUX is not set",
    "# CONFIG_NF_CONNTRACK_FTP is not set",
    "# CONFIG_NF_CONNTRACK_IRC is not set",
    "# CONFIG_NF_CONNTRACK_SIP is not set",
    "# CONFIG_X86_MSR is not set",
    "# CONFIG_X86_CPUID is not set",
    "# CONFIG_X86_IOPL_IOPERM is not set",
    "# CONFIG_MODIFY_LDT_SYSCALL is not set",
    "# CONFIG_BINFMT_MISC is not set",
    "# CONFIG_DEVPORT is not set",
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
    "CONFIG_MEMCG_V1",
    "CONFIG_CPUSETS_V1",
    "CONFIG_CGROUP_DEBUG",
    "CONFIG_CGROUP_DEVICE",
    "CONFIG_CGROUP_NET_CLASSID",
    "CONFIG_NET_CLS_CGROUP",
    "CONFIG_CGROUP_NET_PRIO",
    "CONFIG_IA32_EMULATION",
    "CONFIG_SLAB_MERGE_DEFAULT",
    "CONFIG_9P_FS",
    "CONFIG_NET_9P",
    "CONFIG_SECURITY_SELINUX",
    "CONFIG_NF_CONNTRACK_FTP",
    "CONFIG_NF_CONNTRACK_IRC",
    "CONFIG_NF_CONNTRACK_SIP",
    "CONFIG_X86_MSR",
    "CONFIG_X86_CPUID",
    "CONFIG_X86_IOPL_IOPERM",
    "CONFIG_MODIFY_LDT_SYSCALL",
    "CONFIG_BINFMT_MISC",
    "CONFIG_DEVPORT",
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
    "CONFIG_EFI_VARS_PSTORE",
    "CONFIG_EARLY_PRINTK_USB",
    "CONFIG_EARLY_PRINTK_DBGP",
    "CONFIG_COREDUMP",
    "CONFIG_ELF_CORE",
    "CONFIG_KALLSYMS_ALL",
]
for sym in forbidden_enabled:
    val = kconfig_map.get(sym)
    if val not in (None, "n"):
        fail("kernel-forbidden", f"forbidden option '{sym}={val}' present in {kconfig_path}")

# 2b. Validate optional signed-modules overlay profile (for fike/monangar#7 sysext)
if not os.path.isfile(kconfig_mod_path):
    fail("kernel-signed-modules", f"missing signed-modules overlay fragment at {kconfig_mod_path}")
else:
    mod_lines = {
        ln.strip()
        for ln in open(kconfig_mod_path, "r", encoding="utf-8")
        if ln.strip()
    }
    for req_mod_line in (
        "CONFIG_MODULES=y",
        "CONFIG_MODULE_SIG=y",
        "CONFIG_MODULE_SIG_FORCE=y",
        "CONFIG_MODULE_SIG_ALL=y",
        "CONFIG_MODULE_SIG_SHA512=y",
        'CONFIG_MODULE_SIG_HASH="sha512"',
        "CONFIG_STRICT_MODULE_RWX=y",
        "# CONFIG_MODULE_UNLOAD is not set",
        "# CONFIG_MODVERSIONS is not set",
        "CONFIG_NVME_TCP=m",
        "CONFIG_ISCSI_TCP=m",
        "CONFIG_DM_THIN_PROVISIONING=m",
        "CONFIG_DM_SNAPSHOT=m",
    ):
        if req_mod_line not in mod_lines:
            fail("kernel-signed-modules", f"missing exact directive '{req_mod_line}' in {kconfig_mod_path}")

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
    "cgroup_no_v1=all",
    "page_alloc.shuffle=1",
    "vsyscall=none",
    "slab_nomerge",
    "efi=disable_early_pci_dma",
    "iommu.passthrough=0",
    "iommu.strict=1",
    "oops=panic",
    "panic=10",
    "ro",
):
    if tok not in cmd_tokens:
        fail("cmdline-required", f"missing exact token '{tok}' in {cmdline_path}")
if "sysctl.kernel.io_uring_disabled=2" in cmd_tokens:
    fail("cmdline-forbidden", f"dead no-op token 'sysctl.kernel.io_uring_disabled=2' must not appear in {cmdline_path} (enforced by ipisd)")

# 4. Deterministic A/B GPT partitions with fixed disk/partition UUIDs, type GUIDs, and sizes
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

expected_parts = {
    "ESP": ("C12A7328-F81F-11D2-BA4B-00A0C93EC93B", 512),
    "root-a": ("4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709", 2048),
    "verity-a": ("2C7357ED-EBD2-46D9-AEC1-23D437EC2BF5", 64),
    "root-b": ("4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709", 2048),
    "verity-b": ("2C7357ED-EBD2-46D9-AEC1-23D437EC2BF5", 64),
    "state": ("CA7D7CCB-63ED-4C53-861C-1742536059CC", None),
}
fixed_total_mib = 0
for label, (expected_type, min_mib) in expected_parts.items():
    matching = [ln for ln in sfdisk_lines if f'name="{label}"' in ln]
    if len(matching) != 1:
        fail("partition-required", f"expected exactly 1 partition named '{label}' in {sfdisk_path}")
        continue
    row = matching[0]
    if not re.search(rf"\buuid={uuid_re}\b", row):
        fail("partition-required", f"partition '{label}' missing fixed deterministic uuid= in {sfdisk_path}")
    m_type = re.search(rf"\btype=({uuid_re})\b", row)
    if not m_type or m_type.group(1).upper() != expected_type:
        fail("partition-required", f"partition '{label}' must declare type={expected_type} in {sfdisk_path}")
    if min_mib is not None:
        m_size = re.search(r"\bsize=([0-9]+)([MG])\b", row)
        if not m_size:
            fail("partition-required", f"partition '{label}' missing explicit size= in {sfdisk_path}")
        else:
            sz_mib = int(m_size.group(1)) * (1024 if m_size.group(2) == "G" else 1)
            fixed_total_mib += sz_mib
            if sz_mib < min_mib:
                fail("partition-required", f"partition '{label}' size {sz_mib} MiB < {min_mib} MiB minimum")

default_disk_mib = 8 * 1024
gpt_overhead_mib = 2
remaining_state_mib = default_disk_mib - fixed_total_mib - gpt_overhead_mib
if remaining_state_mib < 3072:
    fail(
        "partition-required",
        f"default 8 GiB disk leaves only {remaining_state_mib} MiB for 'state' (< 3072 MiB required)",
    )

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
daemons = sys_cotes.get("daemons")
if not isinstance(daemons, list) or not daemons:
    fail("manifest-required", "system_cotes.daemons must be non-empty")
else:
    if "/usr/libexec/ibitus/asoium" in daemons:
        fail("manifest-required", "system_cotes.daemons must not list unimplemented /usr/libexec/ibitus/asoium (deferred to v0.4.0)")
    seen_daemons = set()
    for d in daemons:
        if not isinstance(d, str) or not d.startswith("/usr/libexec/ibitus/"):
            fail("manifest-required", f"system_cotes.daemons entry '{d}' must reside under /usr/libexec/ibitus/")
        elif d in seen_daemons:
            fail("manifest-required", f"duplicate system_cotes.daemons entry '{d}'")
        else:
            seen_daemons.add(d)
    for req_daemon in (
        "/usr/libexec/ibitus/oquenad",
        "/usr/libexec/ibitus/arond",
        "/usr/libexec/ibitus/ocad",
        "/usr/libexec/ibitus/pisand",
        "/usr/libexec/ibitus/maiand",
        "/usr/libexec/ibitus/pisasud",
        "/usr/libexec/ibitus/ntp-daemon",
        "/usr/libexec/ibitus/ntp-ctl",
    ):
        if req_daemon not in daemons:
            fail("manifest-required", f"system_cotes.daemons missing '{req_daemon}'")

storage_utils = manifest.get("storage_utils", {})
storage_bins = storage_utils.get("binaries")
if not isinstance(storage_bins, list) or not storage_bins:
    fail("manifest-required", "storage_utils.binaries must be non-empty")
else:
    seen_storage = set()
    for sb in storage_bins:
        if not isinstance(sb, str) or not sb.startswith("/usr/sbin/"):
            fail("manifest-required", f"storage_utils.binaries entry '{sb}' must reside under /usr/sbin/")
        elif sb in seen_storage:
            fail("manifest-required", f"duplicate storage_utils.binaries entry '{sb}'")
        else:
            seen_storage.add(sb)
    for req_util in (
        "/usr/sbin/cryptsetup",
        "/usr/sbin/ibitus-dm-crypt",
        "/usr/sbin/losetup",
        "/usr/sbin/veritysetup",
        "/usr/sbin/blkdiscard",
    ):
        if req_util not in storage_bins:
            fail("manifest-required", f"storage_utils.binaries missing '{req_util}'")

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
