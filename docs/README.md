# Monangar Build & PoC Harness Documentation

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** owns the immutable Linux `6.12+` KSPP kernel build, deterministic EROFS + `dm-verity` rootfs packing, rootless signed UKI + GPT A/B disk assembly, and QEMU/KVM + OVMF + `swtpm` functional test scripts for IbitusOS.

See the unified guides and acceptance matrices on the [IbitusOS Documentation Portal](https://fike.github.io/ibitus-os/docs/tutorials/quickstart-poc1.html) (or in the sibling checkout at [`quickstart-poc1.md`](../../ibitus-os/docs/tutorials/quickstart-poc1.md), [`reproducible-uki-erofs-images.md`](../../ibitus-os/docs/how-to/reproducible-uki-erofs-images.md), and [`poc-gates-and-status.md`](../../ibitus-os/docs/reference/poc-gates-and-status.md)).

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./assets/boot-chain-immutable-ab.svg)

## Script Inventory

| Script | Dry-Run Support | Purpose |
| :--- | :--- | :--- |
| [`../scripts/build-kernel.sh`](../scripts/build-kernel.sh) | `--dry-run` | Verifies Linux `6.12.121` SHA-256 against `kernel.org/sha256sums.asc`, merges `kernel/linux-6.12-kspp.config`, enforces KSPP Kconfig invariants, and builds `bzImage` |
| [`../scripts/build-erofs-verity.sh`](../scripts/build-erofs-verity.sh) | `--dry-run` | Rejects SUID/SGID or shells in staged rootfs, builds deterministic `zstd` EROFS + SHA-256 `dm-verity` hash tree, verifies integrity, and emits `ibitus-rootfs.verity.env` |
| [`../scripts/build-uki-disk.sh`](../scripts/build-uki-disk.sh) | `--dry-run` | Assembles signed `systemd-boot` + Slot A/B UKIs embedding `PARTUUID` `dm-mod.create="verity-root,..."` and writes `ESP`, `root-{a,b}`, `verity-{a,b}`, and optional full-partition `ext4` state into an 8 GiB A/B GPT image |
| [`../scripts/run-qemu-poc1.sh`](../scripts/run-qemu-poc1.sh) | `--dry-run`, `--allow-reboot` | Launches `swtpm` TPM 2.0 CRB + QEMU/KVM (`q35,smm=on,accel=kvm`) with writable per-run `OVMF_VARS.fd`, `virtio-rng-pci`, and user-mode port forwarding |
| [`../scripts/run-poc1-functional.sh`](../scripts/run-poc1-functional.sh) | `--dry-run` | End-to-end PoC-1 test: builds kernel + static-pie musl `ipisd`/`oquenad` + host `ibctl`, boots VM, asserts `boot < 10 s`, `ipisd_rss < 8 MiB`, `dm_verity_enforced`, `tpm_ready`, `tecus` saga commit, and Cedar default-deny |
| [`../scripts/run-dogfood-e2e.sh`](../scripts/run-dogfood-e2e.sh) | `--dry-run` | Full 6-System-Cotis Dogfood E2E test with `--format-state` `ext4` on `/dev/vda6`, TPM/Factotum, Netlink, Tier 1 `ibitus-cotis-probe`, inspect bundle, and live `ibctl node reboot` cross-reboot state check |
| [`../image/verify-manifest.sh`](../image/verify-manifest.sh) | *(always fast)* | Enforces kernel Kconfig, `.cmdline`, A/B partition labels, and forbidden binary invariants |

## Benchmark & Acceptance Criteria

PoC-1 Boot & RPC thresholds plus the 6-System-Cotis Dogfood MVP flow (persistent `ext4` `/var/lib/ibitus` across warm reboot) are verified in QEMU/KVM + OVMF + `swtpm`; remaining hardware/VMM/eBPF PoC-2..5 gates below define planned Phase 2–3 criteria:

- [Benchmark Methodology & Protocol](../benchmarks/README.md)
- [PoC-1 Machine-Readable Gate Thresholds](../benchmarks/poc1-gate.toml)
