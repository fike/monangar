# Monangar

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** *(from Old Tupi **monhangara** — **"maker / builder"**)* is the reproducible kernel, **UKI** (Unified Kernel Image — signed kernel + command line), deterministic **EROFS** + **`dm-verity`** (read-only compressed filesystem with SHA-256 block-level integrity verification) image factory, and empirical QEMU/KVM harness for **IbitusOS** under **Apache-2.0**.

> **What is IbitusOS?** An immutable, zero-root, API-first distributed server operating system with no SSH daemon, host shell, or mutable package manager—all administration happens over post-quantum TLS 1.3 mTLS gRPC APIs.

- **Portal:** [https://fike.github.io/ibitus-os/](https://fike.github.io/ibitus-os/) · **5-Min Intro:** [IbitusOS in 5 Minutes](https://fike.github.io/ibitus-os/docs/tutorials/ibitusos-in-5-minutes.html) · **Docs Portal:** [https://fike.github.io/ibitus-os/docs/](https://fike.github.io/ibitus-os/docs/)
- **Local Docs:** [`docs/README.md`](./docs/README.md) · **Benchmark Protocol:** [`benchmarks/README.md`](./benchmarks/README.md)

---

## Measured Immutable Boot Flow

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./docs/assets/boot-chain-immutable-ab.svg)

## Choose Your Path

| Path | Best For | Requires |
| :--- | :--- | :--- |
| **Offline dry-runs (`./scripts/verify.sh --strict`)** | PR review, CI, machines without KVM | Bash, `shellcheck`, `uirapia` (optional) |
| **Containerized builder (`toolchain/Dockerfile`)** | Reproducible kernel/EROFS builds without host clutter | Podman or Docker (`USER ibitus`, non-root) |
| **Live KVM VM (`run-poc1-functional.sh`, etc.)** | Full boot, `dm-verity`, TPM2, rollback & `sysext` tests | `/dev/kvm`, OVMF, `swtpm`, sibling `../ibitus-os`, Python 3.14 (for `sysext`) |

### Pipeline Dependency Order

`build-kernel.sh` (`--profile monolithic|signed-modules`) + `build-ntpd-rs.sh` → `build-erofs-verity.sh` → `build-uki-disk.sh` (`--day0-seed`, `--slot-b-tries`, `--luks-keyfile`, `--prod-profile`) → `build-installer-media.sh` → `build-release-images.sh` / `package-release.sh` (factory tarball + 11 reproducible UKI/disk/ISO release assets + CycloneDX 1.6 SBOM/VEX + `SHA256SUMS.txt`). Extensions run separately via `build-sysext.sh` (**Python 3.14** `compression.zstd`, mandatory `--kernel-cert` for `.ko*`).

### Online vs. Offline Script Boundary

| Mode | Scripts | Network Behavior |
| :--- | :--- | :--- |
| **Online (downloads inputs)** | `build-kernel.sh`, `build-ntpd-rs.sh`, `package-release.sh` *(without `--offline`)* | Downloads PGP/SHA-256-pinned tarballs from `kernel.org` / upstream crates |
| **Fully Offline** | `image/verify-manifest.sh`, `build-erofs-verity.sh`, `build-uki-disk.sh`, `build-sysext.sh`, `run-qemu-poc1.sh`, `run-sysext-e2e.sh`, `run-kernel-caps-e2e.sh` | Zero outbound network access required |

## Verified `v0.2.0` Capabilities

- **Kernel Hardening (`kernel/linux-6.12-kspp.config`, `scripts/build-kernel.sh`):** Downloads and verifies PGP + SHA-256 checksums against `cdn.kernel.org`, merges KSPP flags (`CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y`, `CONFIG_EROFS_FS=y`, `CONFIG_DM_VERITY=y`, `CONFIG_DM_INIT=y`, legacy cgroup v1 symbols such as `CONFIG_MEMCG_V1`/`CONFIG_CPUSETS_V1`/`CONFIG_CGROUP_CPUACCT` unset + `cgroup_no_v1=all`), enables the `v0.3.0` Kubernetes/Cilium/CSI profile (`CONFIG_DEBUG_INFO_BTF=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_PSI=y`, `veth`/bridge/VLAN/VXLAN/Geneve/bonding/VRF/`nftables`, NVMe multipath, VirtIO-SCSI, `XFS`; signed `.ko` modules `NVME_TCP`/`ISCSI_TCP`/`DM_THIN_PROVISIONING`/`DM_SNAPSHOT` in `--profile signed-modules`), removes DRM/sound/Bluetooth/wireless drivers, and compiles Linux `6.12.121` (`pahole` required for BTF).
- **Signed Static `ntpd-rs` NTS Time Sync (`scripts/build-ntpd-rs.sh`):** Verifies pinned `ntpd-rs` `v1.9.0` SHA-256 checksums (`image/ntpd-rs.sha256`) and cross-compiles static-pie `musl` `ntp-daemon` and `ntp-ctl` with Network Time Security (NTS) enabled for `arond`'s fail-closed clock gate.
- **Rootless Zero-Shell Image Assembly (`scripts/build-erofs-verity.sh`, `scripts/build-uki-disk.sh`):** Refuses any SUID/SGID files or forbidden binaries (`/bin/sh`, `sshd`, `sudo`, `/etc/passwd`), packs deterministic `zstd` EROFS + `dm-verity`, signs `systemd-boot` and Slot A/B UKIs via `sbsign`/`sbverify`, and populates an **8 GiB** A/B GPT disk without `sudo` or loopback devices (with optional `--format-state` `ext4` or `--luks-keyfile` TPM2-ready LUKS2 on `/dev/vda6`).
- **Measured Real-VM PoC-1 Run (`scripts/run-poc1-functional.sh`):** Boots QEMU/KVM + OVMF UEFI + `swtpm` TPM 2.0 in **`5.723 s`** (`< 10.0 s` gate) with `ipisd` at **`1.28 MiB` RSS** (`< 8.0 MiB` gate), live `dm_verity_enforced = true`, `tpm_ready = true`, crash-safe `tecus` WAL saga commit (`confirm-boot`), and Cedar default-deny verification.
- **Measured 6-Cotis Dogfood E2E Run (`scripts/run-dogfood-e2e.sh`):** Boots the full 6-System-Cotis stack (`oquenad`, `pisasud`, `arond`, `pisand`, `ocad`, `maiand`) in **`5.475 s`** (`ipisd` at **`1.39 MiB` RSS**; idle rerun `5.555 s` / `1.38 MiB`), exercises TPM CRB + ES256 Factotum JWTs, live Netlink/WireGuard, Tier 1 `ibitus-cotis-probe` execution, persistent volumes/slots on `/dev/vda6` (`ext4`), and verified cross-reboot state preservation via `ibctl node reboot`.
  - *Reading the boot timer:* Once disk mounts, `ipisd` starts all 6 System Cotes in **`~0.18 s`** (idle warm reboot **`~2.3 s`**). The `~5.5 s` polled harness figure includes UEFI startup plus an initial `5.0 s` client retry over QEMU's virtual port (`hostfwd`); actual cold-boot readiness measured directly from serial logs was **`5.59–5.80 s`** under light load, **`7.24 s`** under busy CI contention (where the polled timer stepped +5 s to `10.71–10.79 s`), and **`9.15 s`** during a `10.80` burst—see [`benchmarks/README.md`](./benchmarks/README.md).
- **Measured `v0.2.0` Substrate & 3-Fail Rollback E2E (`scripts/run-v020-substrate-e2e.sh`):** Verifies static `musl` `ntpd-rs`, `i6300esb` hardware watchdog, live **`systemd-boot` 3-fail Slot B → Slot A rollback (`21.448–28.662 s`)**, rootless LUKS2 state header formatting, and ESP Day-0 seed placement (using an unsigned JSON stub checked via `mdir`; `ipisd` Ed25519 signature verification is covered by Rust unit/integration tests).
- **Signed Read-Only `sysext` Pipeline (`scripts/build-sysext.sh`, `scripts/run-sysext-e2e.sh`):** Builds reproducible EROFS + detached `dm-verity` v1 system extensions with Ed25519 `ibitus-sysext-v1` signatures, CMS-verified `.ko`/`.ko.zst` modules, negative pre-pack rejections, and `pisasud` superblock/Merkle root parity checks.

---

## Repository Map

| Path | Responsibility |
| :--- | :--- |
| [`kernel/`](./kernel) | Hardened Linux `6.12+` LTS KSPP fragment (`linux-6.12-kspp.config`) and immutable `.cmdline` |
| [`image/`](./image) | 8 GiB A/B GPT layout (`partitions-ab.sfdisk`), rootfs invariant manifest (`rootfs-manifest.toml`), `ntpd-rs.sha256`, and verifier |
| [`scripts/`](./scripts) | `build-kernel.sh`, `build-ntpd-rs.sh`, `build-erofs-verity.sh`, `build-uki-disk.sh`, `build-installer-media.sh`, `build-release-images.sh`, `package-release.sh`, `build-sysext.sh`, `run-qemu-poc1.sh`, `run-poc1-functional.sh`, `run-dogfood-e2e.sh`, `run-v020-substrate-e2e.sh`, `run-sysext-e2e.sh`, `run-kernel-caps-e2e.sh` |
| [`toolchain/`](./toolchain) | Non-root container `Dockerfile` (`USER ibitus`) and host dependency detector (`check-host-deps.sh`) |
| [`benchmarks/`](./benchmarks) | Rigorous benchmark methodology and machine-readable PoC-1 Go/No-Go gates (`poc1-gate.toml`) |
| [`docs/`](./docs/README.md) | Script & partition documentation index linking cleanly to the main Diátaxis portal |

---

## Quick Start & Quality Gates

```bash
# Recommended unified pre-PR gate (fast offline checks + all script dry-runs + uirapia):
./scripts/verify.sh --strict

# Or run individual checks:
./toolchain/check-host-deps.sh
./image/verify-manifest.sh
bash -n image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
shellcheck image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
./scripts/build-kernel.sh --dry-run
./scripts/build-ntpd-rs.sh --dry-run
./scripts/build-erofs-verity.sh --dry-run
./scripts/build-uki-disk.sh --dry-run
./scripts/run-qemu-poc1.sh --dry-run
./scripts/run-poc1-functional.sh --dry-run
./scripts/run-dogfood-e2e.sh --dry-run
./scripts/build-sysext.sh --dry-run
./scripts/run-v020-substrate-e2e.sh --dry-run
./scripts/run-sysext-e2e.sh --dry-run
./scripts/run-kernel-caps-e2e.sh --dry-run
./scripts/test-sync-agents.sh
uirapia scan . --git-history=auto

# Run full real QEMU/KVM + OVMF + swtpm PoC-1, Dogfood, v0.2.0 substrate & sysext tests (requires sibling ../ibitus-os):
./scripts/run-poc1-functional.sh
./scripts/run-dogfood-e2e.sh
./scripts/run-v020-substrate-e2e.sh
./scripts/run-sysext-e2e.sh
./scripts/run-kernel-caps-e2e.sh
```

Automated gates live in [`.sumex/pipeline.ts`](./.sumex/pipeline.ts) with AppSec policy in [`uirapia.toml`](./uirapia.toml).

## License

Licensed under the [Apache License, Version 2.0](./LICENSE). See [`NOTICE`](./NOTICE), [`SECURITY.md`](./SECURITY.md), [`GOVERNANCE.md`](./GOVERNANCE.md), and [`AGENTS.md`](./AGENTS.md).
