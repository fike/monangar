# Changelog

<!-- SPDX-License-Identifier: Apache-2.0 -->

All notable changes to Monangar are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-18

### Added

- **Dogfood E2E Persistent-State & Reboot Harness (`scripts/build-uki-disk.sh`, `scripts/run-qemu-poc1.sh`, `scripts/run-dogfood-e2e.sh`, `kernel/linux-6.12-kspp.config`)**: Enabled `CONFIG_EXT4_FS=y`, added rootless `--format-state` (`ext4` on `/dev/vda6`), `--allow-reboot` (`-no-reboot` opt-out), and `run-dogfood-e2e.sh` verifying all 6 System Cotes, Tier 1 execution, and cross-reboot persistence (`5.476 s` PoC-1 / `5.539 s` Dogfood, `0.76 MiB` / `0.85 MiB` PID 1 RSS).
- **Hardened Kernel, A/B Partitions & Reproducible Image Factory (`kernel/`, `image/`, `toolchain/`, `scripts/`, `benchmarks/`)**: Linux `6.12+` LTS KSPP baseline, immutable UKI `cmdline.txt`, GPT A/B partition layout, non-root build toolchain, deterministic EROFS + `dm-verity` builder, QEMU PoC-1 suite, and empirical benchmark protocol.
- **Multi-Agent Harness & Zero-Drift Sync (`AGENTS.md`, `kernel/AGENTS.md`, `.agents/`, `scripts/sync-agents.sh`)**: Added skills (`kernel-kspp-and-manifest-audit`, `poc-benchmark-protocol`, `tech-writer-docs`, `oss-governance-and-release`, `verify-and-release-gates`, `sync-agent-harness`), subagents (`kernel-and-image-hardener`, `benchmark-and-poc-auditor`, `tech-writer`, `release-governance-steward`), and multi-IDE adapter projection.
- **OpenSSF Governance, DCO & Verifiable Quality Gates (`scripts/verify.sh`, `scripts/release-check.sh`, `.github/workflows/`, `.sumex/pipeline.ts`, `uirapia.toml`)**: Added Apache-2.0 governance, SHA-pinned CI/DCO/CodeQL/Scorecard/SLSA release workflows, staged `.sumex/pipeline.ts` (zero `bash -c`), SPDX, `bash -n`, `shellcheck`, SARIF 2.1.0, and CycloneDX SBOM checks.

### Fixed

- **Supply-Chain Pinning, KSPP Parity, Reproducibility & UEFI Secure Boot E2E (`#3`, `#4`, `#5`)**: Enforced `kernel.org` PGP verification (`kernel/keys/kernel-org-autosigner.gpg`) and SHA-256 tarball pinning (`kernel/linux-6.12.sha256`), added `CONFIG_CFS_BANDWIDTH=y` and `CONFIG_EFIVAR_FS=y` with strict post-`olddefconfig` verbatim Kconfig verification, proved bit-for-bit double-build reproducibility across all 7 kernel/EROFS/dm-verity/UKI/ESP/ext4/GPT artifacts, enabled real OVMF UEFI Secure Boot + negative `dm-verity` `restart_on_corruption` E2E, pinned `toolchain/Dockerfile` to `ubuntu:26.04@sha256:...`, and verified live PoC-1 and Dogfood 6-Cotis QEMU suites with Uirapia v0.3.0 (`0` findings).
