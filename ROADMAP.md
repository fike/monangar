# Monangar Roadmap

<!-- SPDX-License-Identifier: Apache-2.0 -->

## Phase 0 — Reproducible Image Pipeline Spec (Completed)
- [x] Linux 6.12+ KSPP Kconfig fragment and immutable UKI `.cmdline`
- [x] A/B GPT partition schema and zero-shell rootfs manifest validator
- [x] Deterministic EROFS + `dm-verity` build script and QEMU/OVMF/`swtpm` PoC-1 harness

## Phase 1 — PoC-1 Execution, Dogfood E2E & Signed `sysext` (`v0.2.0`)
- [x] Build real bootable UKI image bundling `ipisd` + `oquenad` (and full 6-System-Cotis stack) from `ibitus-os`
- [x] Validate `<10s` QEMU/OVMF/`swtpm` boot (`5.723 s` PoC-1, `5.475 s` Dogfood) and `ipisd` RSS `<8 MiB` (`1.28 MiB` PoC-1, `1.39 MiB` Dogfood)
- [x] Rootless signed EROFS + detached `dm-verity` `sysext` builder and E2E verification (`build-sysext.sh`, `run-sysext-e2e.sh`)
- [x] Validate automated 3-failure UEFI A/B rollback counter loop end-to-end (`run-v020-substrate-e2e.sh`)
- [ ] Integrate EROFS vs. SquashFS `fio` + page-cache benchmark comparison

## Phase 2–3 — Dual-SPIRE & Multi-Tier PoC-2..5 Harnesses
- Dual-SPIRE (`spire-server-a`/`b` with `swtpm`) automated Bottom Turtle harness for PoC-2
- Layerbase-hardened Tier 1/2A/2B/3 execution & snapshot integrity suite for PoC-3
- `virtio-fs` DAX vs. `9p2000.L` and `asoium`/`raicus` latency suite for PoC-4
- `maiand` zero-SSH incident diagnostics & `io_uring_setup` `EPERM` LSM tests for PoC-5
