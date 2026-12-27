# Monangar Build & PoC Harness Documentation

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** owns the immutable Linux `6.12+` KSPP kernel build, static `musl` `ntpd-rs` NTS time daemon, deterministic EROFS + `dm-verity` rootfs and `sysext` packing, rootless signed `systemd-boot` + UKI + 8 GiB GPT A/B disk assembly, and QEMU/KVM + OVMF + `swtpm` functional test scripts for **IbitusOS** (an immutable, zero-root, API-first distributed server OS without SSH or host shells).

New to the project? Start with [IbitusOS in 5 Minutes](https://fike.github.io/ibitus-os/docs/tutorials/ibitusos-in-5-minutes.html), or jump to the source guides in [`ibitus-os/docs/`](https://github.com/fike/ibitus-os/blob/main/docs/README.md): [`quickstart-poc1.md`](https://github.com/fike/ibitus-os/blob/main/docs/tutorials/quickstart-poc1.md), [`reproducible-uki-erofs-images.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/reproducible-uki-erofs-images.md), and [`poc-gates-and-status.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/poc-gates-and-status.md).

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./assets/boot-chain-immutable-ab.svg)

## Script Inventory

| Script | Dry-Run Support | Purpose |
| :--- | :--- | :--- |
| [`../scripts/build-kernel.sh`](../scripts/build-kernel.sh) | `--dry-run` | Verifies Linux `6.12.121` SHA-256 against `kernel.org/sha256sums.asc`, merges `kernel/linux-6.12-kspp.config`, enforces KSPP Kconfig invariants, and builds `bzImage` |
| [`../scripts/build-ntpd-rs.sh`](../scripts/build-ntpd-rs.sh) | `--dry-run` | Verifies pinned `ntpd-rs` `v1.9.0` SHA-256 (`image/ntpd-rs.sha256`) and cross-compiles static-pie `musl` `ntp-daemon` and `ntp-ctl` (NTS enabled) |
| [`../scripts/build-erofs-verity.sh`](../scripts/build-erofs-verity.sh) | `--dry-run` | Rejects SUID/SGID or shells in staged rootfs, builds deterministic `zstd` EROFS + SHA-256 `dm-verity` hash tree, verifies integrity, and emits `ibitus-rootfs.verity.env` |
| [`../scripts/build-sysext.sh`](../scripts/build-sysext.sh) | `--dry-run` | Fail-closed pre-pack audit (zero-shell, non-executable firmware, signed `.ko` CMS check) and deterministic Ed25519-signed EROFS + `dm-verity` `sysext` builder (`ibitus-sysext-v1`) |
| [`../scripts/build-uki-disk.sh`](../scripts/build-uki-disk.sh) | `--dry-run` | Assembles signed `systemd-boot` + Slot A/B UKIs (with optional `--day0-seed` and `--slot-b-tries`) embedding `PARTUUID` `dm-mod.create="verity-root,..."` and writes `ESP`, `root-{a,b}`, `verity-{a,b}`, and optional `ext4` or LUKS2 (`--luks-keyfile`) state into an 8 GiB A/B GPT image |
| [`../scripts/run-qemu-poc1.sh`](../scripts/run-qemu-poc1.sh) | `--dry-run`, `--allow-reboot` | Launches `swtpm` TPM 2.0 CRB + QEMU/KVM (`q35,smm=on,accel=kvm`) with writable per-run `OVMF_VARS.fd`, optional `--smbios-seed` / `--watchdog`, `virtio-rng-pci`, and user-mode port forwarding |
| [`../scripts/run-poc1-functional.sh`](../scripts/run-poc1-functional.sh) | `--dry-run` | End-to-end PoC-1 test: builds kernel + static-pie musl `ipisd`/`oquenad` + host `ibctl`, boots VM, asserts `boot < 10 s`, `ipisd_rss < 8 MiB`, `dm_verity_enforced`, `tpm_ready`, `tecus` saga commit, and Cedar default-deny |
| [`../scripts/run-dogfood-e2e.sh`](../scripts/run-dogfood-e2e.sh) | `--dry-run` | Full 6-System-Cotis Dogfood E2E test with `--format-state` `ext4` on `/dev/vda6`, TPM/Factotum, Netlink, Tier 1 `ibitus-cotis-probe`, inspect bundle, and live `ibctl node reboot` cross-reboot state check |
| [`../scripts/run-v020-substrate-e2e.sh`](../scripts/run-v020-substrate-e2e.sh) | `--dry-run` | End-to-end `v0.2.0` (`#6`) substrate test: static `musl` `ntpd-rs`, Day-0 seed, SMBIOS OEM, `i6300esb` watchdog, live `systemd-boot` 3-fail Slot B -> Slot A rollback, and rootless LUKS2 state header verification |
| [`../scripts/run-sysext-e2e.sh`](../scripts/run-sysext-e2e.sh) | `--dry-run` | Functional negative audit tests, build reproducibility, signed `.ko`/`.ko.zst` CMS check, and QEMU/KVM + OVMF Secure Boot + `swtpm` read-only EROFS + `dm-verity` `sysext` E2E verification |
| [`../scripts/package-release.sh`](../scripts/package-release.sh) | `--dry-run`, `--verify` | Packages deterministic `monangar-${TAG}-factory.tar.gz`, CycloneDX 1.6 SBOM, and `SHA256SUMS.txt` (with optional keyed Cosign signing and GitHub Release upload in Sumex `release` stage) |
| [`../scripts/run-scorecard.sh`](../scripts/run-scorecard.sh) | `--dry-run`, `--offline` | Runs local OpenSSF Scorecard checks (native `scorecard` or pinned container digest) and compares against published API scores on `scheduled` runs |
| [`../scripts/upload-sarif.sh`](../scripts/upload-sarif.sh) | `--dry-run`, `--optional` | Uploads gzip+base64 Uirapia SARIF 2.1.0 results directly to GitHub Code Scanning via REST API on Sumex `post_merge` runs |
| [`../image/verify-manifest.sh`](../image/verify-manifest.sh) | *(always fast)* | Enforces kernel Kconfig, `.cmdline`, A/B partition labels, and forbidden binary invariants |

## Benchmark & Acceptance Criteria

PoC-1 Boot & RPC thresholds plus the 6-System-Cotis Dogfood MVP flow (persistent `ext4` `/var/lib/ibitus` across warm reboot) are verified in QEMU/KVM + OVMF + `swtpm`; remaining hardware/VMM/eBPF PoC-2..5 gates below define planned Phase 2–3 criteria:

- [Benchmark Methodology & Protocol](../benchmarks/README.md)
- [PoC-1 Machine-Readable Gate Thresholds](../benchmarks/poc1-gate.toml)
