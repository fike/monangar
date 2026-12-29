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
| **PoC-1** | UKI + EROFS + `dm-verity` A/B + `ipisd` + 6 System Cotes + `ext4`/LUKS2 state + `sysext` | Boot `<10s` (`5.723 s` PoC-1 · `5.475 s` Dogfood; idle rerun `5.488 s` / `5.555 s`), `ipisd` RSS `<8 MiB` (`1.28 MiB` PoC-1 · `1.39 MiB` Dogfood; rerun `1.38–1.40 MiB`), `100k` RPCs + `1k` `oquenad` restarts, `24h` TLS rotation, cross-reboot `ext4`, 3-fail UEFI A/B rollback (`21.448–28.662 s`) | **PoC-1, 6-Cotis Dogfood, `sysext` & 3-Fail UEFI Rollback PASS** (`100k`/`24h` soak & remote TUF in progress) |
| **PoC-2** | `arond` (`/dev/tpmrm0` CRB, SRK-sealed ES256 Factotum, `ntpd-rs` NTS clock gate, TPM quotes & auto SVID renewal live; dual-SPIRE HA Ph. 2) | Zero-touch attestation, `0` handshake errors on Server A kill, `+2h`/`+25h` clock skew fail-closed gate | **Local TPM/NTS/Quotes/Renewal PASS · HA SPIRE Planned (Phase 2)** |
| **PoC-3** | `ocad` multi-tier (2-stage Tier 1 trampoline, 51-syscall seccomp, `ibitus-cotis-probe` & Debug PTY live; `youki`, Firecracker, CH, WASI 0.3 Ph. 3) | CH `p99 <25ms` under concurrent load, FC wake `<100ms`, Writeback+ cache durability, guest clock resync | **Tier 1 & Debug PTY PASS · VMMs/WASI Planned (Phase 3)** |
| **PoC-4** | `pisand` (`NETLINK_ROUTE`, live WireGuard Generic Netlink, DHCPv4/SLAAC/DNS live) + `raicus`/`asoium`, `virtio-fs` DAX vs 9P, `iceoryx2` | `>=30%` local sockmap gain, `<=15%` p99 `asoium` overhead at 3,200 RPS, `>10x` `virtio-fs` over 9P | **Netlink/WG/DHCPv4/SLAAC PASS · `raicus`/`asoium` Planned (Phase 2–3)** |
| **PoC-5** | `maiand` (`InspectService`, `pstore`, hardware telemetry, `WatchEvents`, OpenMetrics/OTLP, LSM JSONL, `ustar` bundle live) + `ibctl` + KRSI eBPF | `<5 min` MTTR on 3 synthetic incidents, Debug Cotis TTL expiry, `io_uring_setup` -> `EPERM` + LSM event | **Inspect/Telemetry/Bundle PASS · KRSI eBPF Planned (Phase 3)** |

## Boot Latency Breakdown (`< 10 s` Gate & Phase Separation)

The automated scripts (`run-poc1-functional.sh` and `run-dogfood-e2e.sh`) start polling `ibctl node info` immediately at `t = 0`. Because QEMU's virtual port forwarder (`hostfwd`) accepts TCP connections before the guest finishes booting, the first `ibctl` attempt waits out its default **`5.0 s` TLS handshake timeout** (`quatiara::transport::TransportTimeouts::default().tls_handshake`) before retrying.

That creates a **5-second step**: idle boots finish inside the first window and report `~5.5 s`, while a busy host pushing real boot slightly past `5 s` jumps to `~10.7 s` even when the VM itself is ready in `7.2 s`.

| Host Load Regime | Early Kernel Init (`kvm_intel`) | Actual Guest Ready (`oquenad: ready`) | First Encrypted API Reply (No Retry Wait) | Polled Harness Timer (`run-*.sh`) | Key Observation |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Idle (`load ~0.23`)** | `0.22–0.27 s` | Ready ~`3.5 s` before the first `5.0 s` timeout | — | **`5.488–5.723 s`** (`5.475–5.555 s` Dogfood) | Warm reboot to `6/6` Cotes: **`~2.3 s`** (`ipisd` `1.38 MiB` RSS) |
| **Light load (`load 0.48–1.24`)** | `3.67 s` *(probe)* | **`5.593–5.803 s`** | **`5.835 s`** | — | `ipisd: mounts ready` → `6/6` Cotes in **`0.18 s`** (`182 ms`, `1.40 MiB` RSS) |
| **Busy CI contention (`load 6.0–7.4`)** | `5.27–6.82 s` | **`7.238 s`** | **`7.502 s`** | **`10.710–10.793 s`** *(+5 s step)* | Concurrent `sumex-worker`/Kata VMs triggered a second `5.0 s` `hostfwd` retry |
| **Heavy burst (`load 10.80`)** | `4.48 s` | **`9.118 s`** (`arond`: `9.147 s`) | — | — | `dm-verity` + EROFS + `ext4` recovery finished in **`0.27 s`** — still **`< 10.0 s`** |

**Why `< 10.0 s` still holds:** `ipisd` and all 6 System Cotes take under **`0.2 s`**, while UEFI firmware POST (`1.05–2.55 s`) and host-load-sensitive kernel startup dominate cold-boot time. Keeping the gate at `< 10.0 s` covers the full verified boot chain (Secure Boot, `dm-verity` without initramfs, TPM 2.0, 6 Cotes, PQ-mTLS + Cedar) and leaves realistic headroom for production LUKS2 TPM unseal, `ntpd-rs` NTS clock sync, physical firmware, and shared CI.
