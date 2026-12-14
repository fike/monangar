---
name: poc-benchmark-protocol
description: "Checklist for authoring and running PoC-1..5 harnesses and system benchmarks complying with IbitusOS's four empirical rigor rules."
license: Apache-2.0
---

# PoC & Benchmark Execution Protocol

1. **Hardware Stabilization:** Set `scaling_governor=performance`, disable turbo boost for sub-microsecond IPC tests, run `>= 1,000 ms` warmup, and record physical core / SMT placement.
2. **Phase Separation:** Never blend cold-start, snapshot restore/wake, and saturated steady-state measurements. Always report `p50`, `p95`, `p99`, `p99.9`, and `max`.
3. **Full Pipeline & Crash Durability:** Account for image + `dm-verity` hash size and RSS; run `SIGKILL` / power-loss durability checks confirming zero lost commits before validating throughput.
4. **PoC-1 Dry-Run Check:** Run `./scripts/run-qemu-poc1.sh --dry-run` and check `benchmarks/poc1-gate.toml`.
