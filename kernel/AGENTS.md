# Kernel, Image & Benchmark Guidelines (`kernel/AGENTS.md`)

<!-- SPDX-License-Identifier: Apache-2.0 -->

Rules applying to `kernel/`, `image/`, `toolchain/`, `scripts/`, and `benchmarks/` in **Monangar**:

1. **KSPP Hardening Mandatory:** Keep `CONFIG_SECURITY_LOCKDOWN_LSM=y`, `CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y`, `CONFIG_SECURITY_LANDLOCK=y`, `CONFIG_BPF_LSM=y`, `CONFIG_EROFS_FS=y`, `CONFIG_DM_VERITY=y`, and `# CONFIG_CGROUP_V1 is not set` in `kernel/linux-6.12-kspp.config`.
2. **Zero Desktop & Media Surface:** Never enable `CONFIG_DRM`, `CONFIG_SOUND`, `CONFIG_SND`, `CONFIG_BT`, or `CONFIG_WLAN`.
3. **Immutable UKI Cmdline:** Preserve `lockdown=integrity`, `lsm=landlock,lockdown,yama,bpf`, `cgroup_no_v1=all`, and `ro` in `kernel/cmdline.txt` (`kernel.io_uring_disabled=2` is enforced in userspace by `ipisd`, not via dead `sysctl.*` cmdline tokens).
4. **Reproducible Rootfs & Zero Shell:** Maintain `forbid_suid_sgid = true`, explicit `forbidden_paths` (`/bin/sh`, `/bin/bash`, `/usr/sbin/sshd`, `/usr/bin/sudo`), and `SOURCE_DATE_EPOCH` determinism.
5. **Empirical Benchmark Discipline:** Enforce all four rules in `benchmarks/README.md` (CPU governor pinned, cold/wake/steady phase separation, full tail percentiles, SIGKILL commit audit).
