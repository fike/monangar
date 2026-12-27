# IbitusOS Benchmarks & Empirical Validation Protocol

<!-- SPDX-License-Identifier: Apache-2.0 -->

Every validation published from **Monangar** follows the four methodological rules defined in the IbitusOS architectural study:

1. **Hardware Stabilization & Variance Control:** Pin `scaling_governor=performance`, disable turbo boost for sub-microsecond microbenchmarks, run at least `1,000 ms` warmup (avoiding ~300 ns frequency-ramp skew in shared-memory IPC), and pin benchmark processes to explicit physical cores (recording SMT sharing vs. distinct cores).
2. **Strict Phase Separation & Tail Percentiles:** Measure and report separately:
   - `(a)` Cold start with flushed caches
   - `(b)` Snapshot restore / wake to first useful byte or query
   - `(c)` Steady-state saturation (40–100 concurrent Cotes at ~70% host CPU)
   Publish `p50`, `p95`, `p99`, `p99.9`, and `max` latencies—never averages alone.
3. **Full Resource & Pipeline Accounting:** For EROFS vs. SquashFS over `dm-verity`, freeze the identical file tree and record image + hash tree size, peak page cache under memory caps, and `fio` random/sequential throughput. Across runtimes (OCI, MicroVM, WASI), compare equivalent distroless images and measure full-pipeline setup plus steady/peak RSS.
4. **Crash Durability Validation:** Every stateful workload benchmark (PostgreSQL/SQLite) must pass abrupt `SIGKILL` / simulated power-loss runs auditing **zero lost committed transactions** before any throughput claim is accepted.

## PoC-1..5 Gate Matrix (`v0.2.0`)

| PoC | Scope | Primary Gate | Current Status |
| :--- | :--- | :--- | :--- |
| **PoC-1** | UKI + EROFS + `dm-verity` A/B + `ipisd` + 6 System Cotes + `ext4`/LUKS2 state + `sysext` | Boot `<10s` (`5.723 s` PoC-1 · `5.475 s` Dogfood), `ipisd` RSS `<8 MiB` (`1.28 MiB` PoC-1 · `1.39 MiB` Dogfood), `100k` RPCs + `1k` `oquenad` restarts, `24h` TLS rotation, cross-reboot `ext4`, 3-fail UEFI A/B rollback (`28.662 s`) | **PoC-1, 6-Cotis Dogfood, `sysext` & 3-Fail UEFI Rollback PASS** (`100k`/`24h` soak & remote TUF in progress) |
| **PoC-2** | `arond` (`/dev/tpmrm0` CRB, SRK-sealed ES256 Factotum, `ntpd-rs` NTS clock gate, TPM quotes & auto SVID renewal live; dual-SPIRE HA Ph. 2) | Zero-touch attestation, `0` handshake errors on Server A kill, `+2h`/`+25h` clock skew fail-closed gate | **Local TPM/NTS/Quotes/Renewal PASS · HA SPIRE Planned (Phase 2)** |
| **PoC-3** | `ocad` multi-tier (2-stage Tier 1 trampoline, 51-syscall seccomp, `ibitus-cotis-probe` & Debug PTY live; `youki`, Firecracker, CH, WASI 0.3 Ph. 3) | CH `p99 <25ms` under concurrent load, FC wake `<100ms`, Writeback+ cache durability, guest clock resync | **Tier 1 & Debug PTY PASS · VMMs/WASI Planned (Phase 3)** |
| **PoC-4** | `pisand` (`NETLINK_ROUTE`, live WireGuard Generic Netlink, DHCPv4/SLAAC/DNS live) + `raicus`/`asoium`, `virtio-fs` DAX vs 9P, `iceoryx2` | `>=30%` local sockmap gain, `<=15%` p99 `asoium` overhead at 3,200 RPS, `>10x` `virtio-fs` over 9P | **Netlink/WG/DHCPv4/SLAAC PASS · `raicus`/`asoium` Planned (Phase 2–3)** |
| **PoC-5** | `maiand` (`InspectService`, `pstore`, hardware telemetry, `WatchNodeEvents`, OpenMetrics/OTLP, LSM JSONL, `ustar` bundle live) + `ibctl` + KRSI eBPF | `<5 min` MTTR on 3 synthetic incidents, Debug Cotis TTL expiry, `io_uring_setup` -> `EPERM` + LSM event | **Inspect/Telemetry/Bundle PASS · KRSI eBPF Planned (Phase 3)** |
