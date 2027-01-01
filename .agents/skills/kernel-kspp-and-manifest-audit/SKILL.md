---
name: kernel-kspp-and-manifest-audit
description: "Procedure for modifying and verifying Linux 6.12+ KSPP configs, UKI cmdline, A/B sfdisk partitions, rootfs manifests, and EROFS+dm-verity scripts in Monangar."
license: Apache-2.0
---

# Kernel KSPP & Rootfs Manifest Audit

1. Keep `kernel/linux-6.12-kspp.config` (and optional `kernel/linux-6.12-kspp-signed-modules.config` overlay for `--profile signed-modules`) free of desktop/media/wireless drivers (`DRM`, `SOUND`, `SND`, `BT`, `WLAN`) and cgroup v1 symbols.
2. Keep `kernel/cmdline.txt` immutable with `lockdown=integrity`, `cgroup_no_v1=all`, and `ro` (`kernel.io_uring_disabled=2` is enforced in userspace by `ipisd`).
3. Update `image/rootfs-manifest.toml` and `image/verify-manifest.sh` together whenever adding System Cotes or trust keys.
4. Verify locally:
   `bash -n image/verify-manifest.sh scripts/build-erofs-verity.sh`
   `shellcheck image/verify-manifest.sh scripts/build-erofs-verity.sh`
   `./image/verify-manifest.sh`
   `./scripts/build-erofs-verity.sh --dry-run`
