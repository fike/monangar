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

## PoC-1..5 Gate Matrix (`v0.3.0` pre-release)

| PoC | Scope | Primary Gate | Current Status |
| :--- | :--- | :--- | :--- |
| **PoC-1** | UKI + EROFS + `dm-verity` A/B + `ipisd` + 7 System Cotes + LUKS2 (`IBTPMv3`) + `sysext` | Boot `<10s` (`3.055 s` strict prod · `4.080 s` 7-Cotis dogfood · `5.329 s` PoC-1), `ipisd` RSS `<8 MiB` (`2.83 MiB` prod · `2.45 MiB` dogfood · `2.05 MiB` PoC-1), `100k` RPCs (`p99 < 15 ms`, measured `397 us` / `62,921 rps`), `1k` forced `SIGKILL` restarts (`0` fail), `17,280` TLS rotations (`0` err, accelerated) + `12 × 5 s` watcher (`4,455` probes, `0` err), 3-fail UEFI A/B rollback (`9.950 s` A/B DR · `12.628 s` substrate), offline `IBESC1\0` LUKS2 DR | **Strict Prod 7/7, A/B DR, Accelerated Soak, Watcher Soak, Dogfood, `sysext` & 3-Fail Rollback PASS** (optional literal 24h wall-clock burn-in available via `--profile full-24h`) |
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

## v0.3.0 Empirical Validation & Soak Results (`fike/monangar#45`)

All results below were measured live on Linux with `/dev/kvm`, OVMF Secure Boot, `swtpm`, and release builds from `quatiara@0dbe9f5e` and `ibitus-os@2dc7e0d` (after fixing four production `D1` bugs uncovered by these suites: `ibitus-os#201`, `#202`, `#203`, `#204`, and `quatiara#50`):

| Suite / Profile | Command | Key Empirical Metrics | Outcome |
| :--- | :--- | :--- | :--- |
| **Strict Prod Profile (7/7 `doctor`)** | `./scripts/run-prod-profile-e2e.sh` | Boot **`3.055 s`** (`<10 s`), `ipisd` RSS **`2.83 MiB`** (`<8 MiB`), custom non-snakeoil `PK`/`KEK`/`db` OVMF Secure Boot, watchdog armed before LUKS2 `IBTPMv3` unseal, live RFC 8915 NTS sync (`ntpd-rs 1.9.0`), `ibctl doctor --profile prod` **`7/7 PASS (0 WAIVED)`**, zero dev flags, untrusted-key UKI rejected | **PASS** |
| **Live A/B Upgrade, Rollback & DR** | `./scripts/run-ab-dr-e2e.sh` | Part A: `v0.2.0 -> v0.3.0` over `IBTPMv3` LUKS2 (`ab-dr-persist-vol` preserved). Part B: 3-fail `dm-verity` UEFI rollback `v0.3.0 -> v0.2.0` in **`9.950 s`** (`<30 s`, `boots=4`, `verity_errs=6`, `active_slot=A`). Part C: offline `IBESC1\0` unwrap + keyslot 1 + PBKDF2/AF-merge/XTS rootless decrypt recovering `/volumes/ab-dr-persist-vol.json` and `/tecus/pisasud.jsonl` | **PASS** |
| **PoC-1 Soak (`accelerated`)** | `./scripts/run-poc1-soak.sh --profile accelerated` | **`100,000`** PQ-mTLS RPCs in `1.589 s` (**`62,921 rps`**, `0` err, `p50=248 us`, `p95=336 us`, **`p99=397 us`**, `p99.9=838 us`, `max=4,078 us`, `fd=15->14`, `rss=20,916->26,636 KiB`); **`1,000`** forced `SIGKILL` `oquenad` restarts in `48.611 s` (`0` fail, `fd=15->15`, `rss=20,424->20,560 KiB`); **`17,280`** atomic TLS rotations in `2.320 s` (`34` probes, `0` hs/rpc err, `fd=15->14`, `rss=20,460->21,172 KiB`) | **PASS** |
| **PoC-1 Soak (`timed-watcher`)** | `./scripts/run-poc1-soak.sh --profile timed-watcher` | **`1,000`** PQ-mTLS RPCs (`10,775 rps`, `p50=361 us`, `p95=1,992 us`, `p99=4,397 us`, `max=7,811 us`, `fd=15->15`); `10` restarts (`0` fail); **`12`** real-interval atomic rotations @ `5 s` (`60.031 s`) via `oquenad`'s 1 s file watcher (**`4,455`** live handshake probes, `0` hs/rpc err, `fd=15->14`, `rss=20,408->21,276 KiB`) | **PASS** |
| **PoC-1 Functional Regression** | `./scripts/run-poc1-functional.sh` | Boot **`5.329 s`**, `ipisd` RSS **`2.05 MiB`**, `dm-verity` tamper aborted fail-closed, untrusted SPIFFE denied | **PASS** |
| **7-Cotis Dogfood Regression** | `./scripts/run-dogfood-e2e.sh` | Boot **`4.080 s`**, `ipisd` RSS **`2.45 MiB`**, `7/7` non-root Cotes, `lsm_denials=4`, `sysext` + OTA Slot B + TPM unseal + cross-reboot `ext4` | **PASS** |
| **v0.2.0 Substrate Regression** | `./scripts/run-v020-substrate-e2e.sh` | `uefi_attempts=4`, `slot_b_exhausted=ibitus-slot-b+0-3.efi`, `fallback_to_slot_a_api=12.628 s`, `verity_errors_logged=10`, Day-0 seed + `ntp-daemon` + LUKS2 | **PASS** |
| **Sysext Regression (QEMU/KVM)** | `./scripts/run-sysext-e2e.sh --require-qemu` | Reproducible EROFS+`dm-verity`+Ed25519+CMS `.ko`/`.ko.zst` checks; RO mount + 1-byte tamper rejected in QEMU/KVM | **PASS** |

> **Soak Duration Honesty Note:** The `accelerated` profile exercises the full `17,280` rotation count (`24 h / 5 s`) using `SIGHUP` back-to-back in `2.320 s`, and `timed-watcher` exercises real `5 s` intervals across `60.031 s` (`12` rotations, `4,455` live handshake probes) via `oquenad`'s 1 s file watcher. Neither substitutes for a literal 24-hour wall-clock burn-in. Run the full burn-in before tagging a production GA release via:
> ```bash
> ./scripts/run-poc1-soak.sh --profile full-24h --report-json out/poc1-soak-full-24h.json
> ```

### Performance Impact of Control-Plane Fixes Discovered by Live Soaks

| Phase | `100,000` RPC Wall Time | Throughput | `p50` | `p99` | Root Cause Fixed |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Before `efivars` cache | Stalled (`>14 min` in `D` state) | — | — | — | `oquenad` read `efivars/SecureBoot-*` on every RPC (UEFI SMM `GetVariable` trap) |
| After `ibitus-os#203` (`OnceLock`) | `260.697 s` | `384 rps` | `41,753 us` | `43,178 us` | Missing `TCP_NODELAY` triggered Linux `40 ms` `TCP_DELACK_MIN` |
| After `quatiara#50` + `ibitus-os#204` (`TCP_NODELAY`) | **`1.589 s`** | **`62,921 rps`** | **`248 us`** | **`397 us`** | **164× faster** (`p99` 38× below `<15 ms` gate) |
