# Changelog

<!-- SPDX-License-Identifier: Apache-2.0 -->

All notable changes to Monangar are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-27

### Added

- **KSPP Kernel Extensions & 8 GiB A/B `systemd-boot` Layout (`#22`, `#25`)**: Enabled `pstore`, hardware watchdog, EDAC, DMI sysfs, and LUKS2/TPM crypto Kconfig options, upgraded to an 8 GiB GPT A/B disk with `PARTUUID`-pinned `dm-mod.create` (`restart_on_corruption`), and added deterministically signed `systemd-boot`.
- **Day-0 Seed, `ntpd-rs`, LUKS2 & Live 3-Fail UEFI Rollback E2E (`#26`)**: Packaged static musl `ntpd-rs 1.9.0`, added Day-0 seed injection, LUKS2 state formatting, and end-to-end 3-failure UEFI A/B fallback validation (`scripts/run-v020-substrate-e2e.sh`).
- **Signed EROFS + Detached `dm-verity` v1 `sysext` Pipeline (`#31`, `#33`, `#36`)**: Added `scripts/build-sysext.sh` and `scripts/run-sysext-e2e.sh` with Ed25519 `ibitus-sysext-v1` signatures, CMS-verified `.ko`/`.ko.zst` modules, and strict `dm-verity` v1 superblock + salted SHA-256 Merkle root parity assertions matching `ibitus-os/crates/pisasud/src/sysext.rs`.
- **Sumex CI Cutover & Offline Release Packaging (`#28`, `#29`, `#30`)**: Promoted `.sumex/pipeline.ts` to primary CI (retiring redundant GitHub Actions `ci.yml`), added offline release packaging/SARIF/Scorecard scripts, and updated `release.yml` default tag to `v0.2.0`.

### Fixed

- **Hardening, Reproducibility & Rootless Key Custody (`#22`, `#23`, `#33`)**: Removed private keys from immutable EROFS, confined all 6 System Cotes non-root, added cmdline allowlist + `ukify inspect` validation, hardened signers/QEMU, pinned `toolchain/Dockerfile`, ordered Cosign signing before asset upload, enforced `--kernel-cert`, bounded decompression, and eliminated audit-to-pack TOCTOU in `build-sysext.sh`.
- **Verified `v0.2.0` Live Telemetry**: PoC-1 (`5.723 s` boot, `1.28 MiB` `ipisd` RSS), 6-Cotis Dogfood E2E (`5.475 s` boot, `1.39 MiB` `ipisd` RSS), `v0.2.0` substrate 3-fail rollback (`28.662 s`), and `sysext` E2E — `0` Uirapia findings.

## [0.1.0] - 2026-12-18

### Added

- **Dogfood E2E Persistent-State & Reboot Harness (`scripts/build-uki-disk.sh`, `scripts/run-qemu-poc1.sh`, `scripts/run-dogfood-e2e.sh`, `kernel/linux-6.12-kspp.config`)**: Enabled `CONFIG_EXT4_FS=y`, added rootless `--format-state` (`ext4` on `/dev/vda6`), `--allow-reboot` (`-no-reboot` opt-out), and `run-dogfood-e2e.sh` verifying all 6 System Cotes, Tier 1 execution, and cross-reboot persistence (`5.476 s` PoC-1 / `5.539 s` Dogfood, `0.76 MiB` / `0.85 MiB` PID 1 RSS).
- **Hardened Kernel, A/B Partitions & Reproducible Image Factory (`kernel/`, `image/`, `toolchain/`, `scripts/`, `benchmarks/`)**: Linux `6.12+` LTS KSPP baseline, immutable UKI `cmdline.txt`, GPT A/B partition layout, non-root build toolchain, deterministic EROFS + `dm-verity` builder, QEMU PoC-1 suite, and empirical benchmark protocol.
- **Multi-Agent Harness & Zero-Drift Sync (`AGENTS.md`, `kernel/AGENTS.md`, `.agents/`, `scripts/sync-agents.sh`)**: Added skills (`kernel-kspp-and-manifest-audit`, `poc-benchmark-protocol`, `tech-writer-docs`, `oss-governance-and-release`, `verify-and-release-gates`, `sync-agent-harness`), subagents (`kernel-and-image-hardener`, `benchmark-and-poc-auditor`, `tech-writer`, `release-governance-steward`), and multi-IDE adapter projection.
- **OpenSSF Governance, DCO & Verifiable Quality Gates (`scripts/verify.sh`, `scripts/release-check.sh`, `.github/workflows/`, `.sumex/pipeline.ts`, `uirapia.toml`)**: Added Apache-2.0 governance, SHA-pinned CI/DCO/CodeQL/Scorecard/SLSA release workflows, staged `.sumex/pipeline.ts` (zero `bash -c`), SPDX, `bash -n`, `shellcheck`, SARIF 2.1.0, and CycloneDX SBOM checks.

### Fixed

- **Supply-Chain Pinning, KSPP Parity, Reproducibility & UEFI Secure Boot E2E (`#3`, `#4`, `#5`)**: Enforced `kernel.org` PGP verification (`kernel/keys/kernel-org-autosigner.gpg`) and SHA-256 tarball pinning (`kernel/linux-6.12.sha256`), added `CONFIG_CFS_BANDWIDTH=y` and `CONFIG_EFIVAR_FS=y` with strict post-`olddefconfig` verbatim Kconfig verification, proved bit-for-bit double-build reproducibility across all 7 kernel/EROFS/dm-verity/UKI/ESP/ext4/GPT artifacts, enabled real OVMF UEFI Secure Boot + negative `dm-verity` `restart_on_corruption` E2E, pinned `toolchain/Dockerfile` to `ubuntu:26.04@sha256:...`, and verified live PoC-1 and Dogfood 6-Cotis QEMU suites with Uirapia v0.3.0 (`0` findings).
