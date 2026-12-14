# Monangar Roadmap

<!-- SPDX-License-Identifier: Apache-2.0 -->

## Phase 0 — Reproducible Image Pipeline Spec (Current)
- [x] Linux 6.12+ KSPP Kconfig fragment and immutable UKI `.cmdline`
- [x] A/B GPT partition schema and zero-shell rootfs manifest validator
- [x] Deterministic EROFS + `dm-verity` build script and QEMU/OVMF/`swtpm` PoC-1 harness

## Phase 1 — PoC-1 Execution & TUF Signing Integration
- Build real bootable UKI image bundling `ipisd` + `oquenad` from `ibitus-os`
- Validate `<10s` QEMU/OVMF/`swtpm` boot, `ipisd` RSS `<8 MiB`, and 3-failure automatic A/B rollback
- Integrate EROFS vs. SquashFS `fio` + page-cache benchmark comparison

## Phase 2–3 — Dual-SPIRE & Multi-Tier PoC-2..5 Harnesses
- Dual-SPIRE (`spire-server-a`/`b` with `swtpm`) automated Bottom Turtle harness for PoC-2
- Layerbase-hardened Tier 1/2A/2B/3 execution & snapshot integrity suite for PoC-3
- `virtio-fs` DAX vs. `9p2000.L` and `asoium`/`raicus` latency suite for PoC-4
- `maiand` zero-SSH incident diagnostics & `io_uring_setup` `EPERM` LSM tests for PoC-5
