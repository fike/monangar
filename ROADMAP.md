# Monangar Roadmap

<!-- SPDX-License-Identifier: Apache-2.0 -->

## Phase 0 — Reproducible Image Pipeline Spec (Completed)
- [x] Linux 6.12+ KSPP Kconfig fragment and immutable UKI `.cmdline`
- [x] A/B GPT partition schema and zero-shell rootfs manifest validator
- [x] Deterministic EROFS + `dm-verity` build script and QEMU/OVMF/`swtpm` PoC-1 harness

## Phase 1 — PoC-1 Execution, Dogfood E2E & Signed `sysext` (Shipped — `v0.2.0`)
- [x] Build real bootable UKI image bundling `ipisd` + `oquenad` (and full 6-System-Cotis baseline stack) from `ibitus-os`
- [x] Validate `<10s` QEMU/OVMF/`swtpm` boot (`5.723 s` PoC-1, `5.475 s` Dogfood) and `ipisd` RSS `<8 MiB` (`1.28 MiB` PoC-1, `1.39 MiB` Dogfood)
- [x] Rootless signed EROFS + detached `dm-verity` `sysext` builder and E2E verification (`build-sysext.sh`, `run-sysext-e2e.sh`)
- [x] Validate automated 3-failure UEFI A/B rollback counter loop end-to-end (`run-v020-substrate-e2e.sh`)

## Phase 1.5 — Production Profile, `IBTPMv3` LUKS2, Installer & Release Media (Shipped — `v0.3.0`)
- [x] Package all **7 System Cotes** (`pisand`, `ntp-daemon` via static `musl` `ntpd-rs v1.9.0` NTS, `arond`, `pisasud`, `ocad`, `maiand`, `oquenad`) with strict rootfs binary parity and zero dev escape hatches
- [x] Enable Linux `6.12.121` Kubernetes, Cilium BTF/eBPF, `overlayfs`, datacenter netlink (`veth`/bond/VLAN/bridge/VRF), NVMe/SCSI, and CSI storage profile (`run-kernel-caps-e2e.sh`)
- [x] Compile 5 hardened static-PIE `musl` C11 storage utilities (`tools/storage-utils/`: `veritysetup`, `ibitus-dm-crypt`, `losetup`, `blkdiscard`, `ibitus-partprobe`) audited by `test-storage-utils.sh --strict` and CodeQL `c-cpp`
- [x] Integrate **`IBTPMv3`** `TPM2_PolicyAuthorize` (`pcr-policy.json`) LUKS2 TPM-unseal, deferred watchdog ordering (`luks2 < watchdog < started 7 System Cotes`), and offline `IBESC1\0` DR (`run-luks2-e2e.sh`, `run-ab-dr-e2e.sh`)
- [x] Verify **Day-0 Maintenance Mode** (TPM-EK-attested PQ-TLS 1.3 bootstrap) and unattended bare-metal **NVMe ISO/UKI/iPXE installer** (`run-maintenance-e2e.sh`, `build-installer-media.sh`, `run-installer-e2e.sh`)
- [x] Achieve **10/10 live QEMU/KVM E2Es** (`3.042 s` strict `--profile prod`, `2.83 MiB` `ipisd` RSS, `7/7 doctor` with custom non-snakeoil PK/KEK/db Secure Boot), `run-poc1-soak.sh` (`100k` RPCs / `1k` `SIGKILL` restarts / `17,280` TLS rotations + `12×5 s` watcher probes), and `.github/workflows/kvm-e2e.yml`
- [x] Ship reproducible `build-release-images.sh` + `package-release.sh` + `.github/workflows/release.yml` with **13 verified release assets** (11 OS/UKI/ISO/policy/cert assets + factory tarball + CycloneDX 1.6 SBOM/VEX), **3 GitHub Actions release secrets** (`IBITUS_UEFI_KEY_PEM`, `IBITUS_UEFI_CERT_PEM`, `IBITUS_PCR_POLICY_KEY_DER_B64`), `--require-release-keys` non-snakeoil validation, and 2-plane Cosign + SLSA Build Provenance signing

## Phase 2–3 — Dual-SPIRE, Burn-In & Multi-Tier PoC-2..5 Harnesses (`v0.4.0+`)
- [ ] Optional literal 24-hour wall-clock soak burn-in (`./scripts/run-poc1-soak.sh --profile full-24h`)
- [ ] Integrate EROFS vs. SquashFS `fio` + page-cache benchmark comparison
- [ ] Dual-SPIRE (`spire-server-a`/`b` with `swtpm`) automated Bottom Turtle harness for PoC-2
- [ ] Layerbase-hardened Tier 1/2A/2B/3 execution & snapshot integrity suite for PoC-3 (Firecracker, Cloud Hypervisor, WASI 0.3)
- [ ] `virtio-fs` DAX vs. `9p2000.L` and `asoium`/`raicus` latency suite for PoC-4
- [ ] `maiand` zero-SSH incident diagnostics & `io_uring_setup` `EPERM` LSM KRSI eBPF tests for PoC-5
