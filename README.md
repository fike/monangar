# Monangar

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** *(from Old Tupi **monhangara** — **"maker / builder"**)* is the reproducible kernel, Unified Kernel Image (UKI), deterministic EROFS + `dm-verity` image factory, and empirical QEMU/KVM Proof-of-Concept harness for **IbitusOS** under **Apache-2.0**.

- **Portal:** [https://fike.github.io/ibitus-os/](https://fike.github.io/ibitus-os/) · **Docs Portal:** [https://fike.github.io/ibitus-os/docs/](https://fike.github.io/ibitus-os/docs/)
- **Local Docs:** [`docs/README.md`](./docs/README.md) · **Benchmark Protocol:** [`benchmarks/README.md`](./benchmarks/README.md)

---

## Measured Immutable Boot Flow

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./docs/assets/boot-chain-immutable-ab.svg)

## Verified PoC-1 Capabilities

- **Kernel Hardening (`kernel/linux-6.12-kspp.config`, `scripts/build-kernel.sh`):** Downloads and verifies SHA-256 checksums against `cdn.kernel.org`, merges KSPP flags (`CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y`, `CONFIG_EROFS_FS=y`, `CONFIG_DM_VERITY=y`, `CONFIG_DM_INIT=y`, `# CONFIG_CGROUP_V1 is not set`), removes DRM/sound/Bluetooth/wireless drivers, and compiles Linux `6.12.121`.
- **Rootless Zero-Shell Image Assembly (`scripts/build-erofs-verity.sh`, `scripts/build-uki-disk.sh`):** Refuses any SUID/SGID files or forbidden binaries (`/bin/sh`, `sshd`, `sudo`, `/etc/passwd`), packs deterministic `zstd` EROFS + `dm-verity`, signs the UKI via `sbsign`/`sbverify`, and populates an 8 GiB A/B GPT disk without `sudo` or loopback devices (with optional `--format-state` persistent `ext4` on `/dev/vda6`).
- **Measured Real-VM PoC-1 Run (`scripts/run-poc1-functional.sh`):** Boots QEMU/KVM + OVMF UEFI + `swtpm` TPM 2.0 in **`5.723 s`** (`< 10.0 s` gate) with `ipisd` at **`1.28 MiB` RSS** (`< 8.0 MiB` gate), live `dm_verity_enforced = true`, `tpm_ready = true`, crash-safe `tecus` WAL saga commit (`confirm-boot`), and Cedar default-deny verification.
- **Measured 6-Cotis Dogfood E2E Run (`scripts/run-dogfood-e2e.sh`):** Boots the full 6-System-Cotis stack (`oquenad`, `pisasud`, `arond`, `pisand`, `ocad`, `maiand`) in **`5.475 s`** (`ipisd` at **`1.39 MiB` RSS**), exercises TPM CRB + ES256 Factotum JWTs, live Netlink/WireGuard, Tier 1 `ibitus-cotis-probe` execution, persistent volumes/slots on `/dev/vda6` (`ext4`), and verified cross-reboot state preservation via `ibctl node reboot`.
- **Signed Read-Only `sysext` Pipeline (`scripts/build-sysext.sh`, `scripts/run-sysext-e2e.sh`):** Builds reproducible EROFS + detached `dm-verity` v1 extensions with Ed25519 `ibitus-sysext-v1` signatures, CMS-verified `.ko`/`.ko.zst` modules, negative pre-pack rejections, and `pisasud` superblock/Merkle root parity checks.

---

## Repository Map

| Path | Responsibility |
| :--- | :--- |
| [`kernel/`](./kernel) | Hardened Linux `6.12+` LTS KSPP fragment (`linux-6.12-kspp.config`) and immutable `.cmdline` |
| [`image/`](./image) | A/B GPT layout (`partitions-ab.sfdisk`), rootfs invariant manifest (`rootfs-manifest.toml`), and verifier |
| [`scripts/`](./scripts) | `build-kernel.sh`, `build-erofs-verity.sh`, `build-uki-disk.sh`, `build-sysext.sh`, `run-qemu-poc1.sh`, `run-poc1-functional.sh`, `run-dogfood-e2e.sh`, `run-sysext-e2e.sh` |
| [`toolchain/`](./toolchain) | Non-root container `Dockerfile` (`USER ibitus`) and host dependency detector (`check-host-deps.sh`) |
| [`benchmarks/`](./benchmarks) | Rigorous benchmark methodology and machine-readable PoC-1 Go/No-Go gates (`poc1-gate.toml`) |
| [`docs/`](./docs/README.md) | Script & partition documentation index linking cleanly to the main Diátaxis portal |

---

## Quick Start & Quality Gates

```bash
./toolchain/check-host-deps.sh
./image/verify-manifest.sh
bash -n image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
shellcheck image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
./scripts/build-kernel.sh --dry-run
./scripts/build-erofs-verity.sh --dry-run
./scripts/build-uki-disk.sh --dry-run
./scripts/run-qemu-poc1.sh --dry-run
./scripts/build-sysext.sh --dry-run
./scripts/run-sysext-e2e.sh --dry-run
./scripts/test-sync-agents.sh
uirapia scan .

# Run full real QEMU/KVM + OVMF + swtpm PoC-1, Dogfood & sysext tests (requires sibling ../ibitus-os):
./scripts/run-poc1-functional.sh
./scripts/run-dogfood-e2e.sh
./scripts/run-sysext-e2e.sh
```

Automated gates live in [`.sumex/pipeline.ts`](./.sumex/pipeline.ts) with AppSec policy in [`uirapia.toml`](./uirapia.toml).

## License

Licensed under the [Apache License, Version 2.0](./LICENSE). See [`NOTICE`](./NOTICE), [`SECURITY.md`](./SECURITY.md), [`GOVERNANCE.md`](./GOVERNANCE.md), and [`AGENTS.md`](./AGENTS.md).
