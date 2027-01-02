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

## PoC-1..5 Gate Matrix (`v0.3.0`)

| PoC | Scope | Primary Gate | Current Status |
| :--- | :--- | :--- | :--- |
| **PoC-1** | UKI + EROFS + `dm-verity` A/B + `ipisd` + 7 System Cotes + LUKS2 (`IBTPMv3`) + `sysext` | Boot `<10s` (`3.042 s` strict prod · `7.644 s` 7-Cotis dogfood · `7.969 s` PoC-1), `ipisd` RSS `<8 MiB` (`2.83 MiB` prod · `2.48 MiB` dogfood · `2.00 MiB` PoC-1), `100k` RPCs (`p99 < 15 ms`, measured `459 us` / `60,320 rps`), `1k` forced `SIGKILL` restarts (`0` fail), `17,280` TLS rotations (`0` err, accelerated) + `12 × 5 s` watcher (`4,455` probes, `0` err), 3-fail UEFI A/B rollback (`9.950 s` A/B DR · `12.628 s` substrate), offline `IBESC1\0` LUKS2 DR | **10/10 KVM E2Es, Release ISO Boot 1/2, Accelerated Soak & Watcher Soak PASS** (optional literal 24h burn-in deferred to `v0.4.0`) |
| **PoC-2** | `arond` (`/dev/tpmrm0` CRB, SRK-sealed ES256 Factotum, `ntpd-rs` NTS clock gate, TPM quotes, auto SVID renewal & offline-expired re-enrollment live; dual-SPIRE HA Ph. 2) | Zero-touch attestation, `0` handshake errors on Server A kill, `+2h`/`+25h` clock skew fail-closed gate | **Local TPM/NTS/Quotes/Renewal/Re-Enroll PASS · HA SPIRE Planned (`v0.4.0`)** |
| **PoC-3** | `ocad` multi-tier (default-deny seccomp allowlist, Landlock LSM W^X, `overlayfs`, Nested Cotes, `openat2` ustar, hardened `ExecCotis` & Debug PTY live; Firecracker, CH, WASI 0.3 Ph. 3) | CH `p99 <25ms` under concurrent load, FC wake `<100ms`, Writeback+ cache durability, guest clock resync | **Tier 1 W^X + Nested Cotes + Debug PTY PASS · VMMs/WASI Planned (`v0.4.0`)** |
| **PoC-4** | `pisand` (`NETLINK_ROUTE`, live WireGuard Generic Netlink, DHCPv4/SLAAC/DNS live) + `raicus`/`asoium`, `virtio-fs` DAX vs 9P, `iceoryx2` | `>=30%` local sockmap gain, `<=15%` p99 `asoium` overhead at 3,200 RPS, `>10x` `virtio-fs` over 9P | **Netlink/WG/DHCPv4/SLAAC PASS · `raicus`/`asoium` Planned (Phase 2–3)** |
| **PoC-5** | `maiand` (`InspectService`, `pstore`, hardware telemetry, `WatchEvents`, OpenMetrics/OTLP, LSM JSONL, `ustar` bundle live) + `ibctl` + KRSI eBPF | `<5 min` MTTR on 3 synthetic incidents, Debug Cotis TTL expiry, `io_uring_setup` -> `EPERM` + LSM event | **Inspect/Telemetry/Bundle PASS · KRSI eBPF Planned (Phase 3)** |

## Boot Latency Breakdown (`< 10 s` Gate & Phase Separation)

The automated scripts (`run-poc1-functional.sh` and `run-dogfood-e2e.sh`) start polling `ibctl node info` immediately at `t = 0`. Because QEMU's virtual port forwarder (`hostfwd`) accepts TCP connections before the guest finishes booting, the first `ibctl` attempt waits out its default **`5.0 s` TLS handshake timeout** (`quatiara::transport::TransportTimeouts::default().tls_handshake`) before retrying.

That creates a **5-second step**: idle boots finish inside the first window and report `~5.5 s`, while a busy host pushing real boot slightly past `5 s` jumps to `~10.7 s` even when the VM itself is ready in `7.2 s`. (The phase table below records the `v0.2.0` 6-Cotis baseline breakdown; in `v0.3.0`, `run-prod-profile-e2e.sh` measures `3.042 s` strict-prod boot and `run-dogfood-e2e.sh` measures `7.644 s` across all 7 System Cotes.)

| Host Load Regime (`v0.2.0` Phase Study) | Early Kernel Init (`kvm_intel`) | Actual Guest Ready (`oquenad: ready`) | First Encrypted API Reply (No Retry Wait) | Polled Harness Timer (`run-*.sh`) | Key Observation |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Idle (`load ~0.23`)** | `0.22–0.27 s` | Ready ~`3.5 s` before the first `5.0 s` timeout | — | **`5.488–5.723 s`** (`5.475–5.555 s` Dogfood) | Warm reboot to `6/6` Cotes: **`~2.3 s`** (`ipisd` `1.38 MiB` RSS) |
| **Light load (`load 0.48–1.24`)** | `3.67 s` *(probe)* | **`5.593–5.803 s`** | **`5.835 s`** | — | `ipisd: mounts ready` → `6/6` Cotes in **`0.18 s`** (`182 ms`, `1.40 MiB` RSS) |
| **Busy CI contention (`load 6.0–7.4`)** | `5.27–6.82 s` | **`7.238 s`** | **`7.502 s`** | **`10.710–10.793 s`** *(+5 s step)* | Concurrent `sumex-worker`/Kata VMs triggered a second `5.0 s` `hostfwd` retry |
| **Heavy burst (`load 10.80`)** | `4.48 s` | **`9.118 s`** (`arond`: `9.147 s`) | — | — | `dm-verity` + EROFS + `ext4` recovery finished in **`0.27 s`** — still **`< 10.0 s`** |

**Why `< 10.0 s` still holds:** `ipisd` and all 7 System Cotes take under **`0.2 s`**, while UEFI firmware POST (`1.05–2.55 s`) and host-load-sensitive kernel startup dominate cold-boot time. Keeping the gate at `< 10.0 s` covers the full verified boot chain (Secure Boot, `dm-verity` without initramfs, TPM 2.0, 7 Cotes, PQ-mTLS + Cedar) and leaves realistic headroom for production LUKS2 TPM unseal, `ntpd-rs` NTS clock sync, physical firmware, and shared CI.

## `v0.3.0` Empirical Validation & Soak Results

Latest bare-metal KVM results collected on `v0.3.0` (`quatiara@84abc15`, `ibitus-os@f4d2356`, `boasaba@79621ec`, `monangar@1159e53` ahead of `v0.3.0` tag) under the strict default `< 10.0 s` boot gate (following Wave 8 hardening and prior fixes `ibitus-os#201`–`#204`, `quatiara#50`):

| Suite / Profile | Command | Key Empirical Metrics | Outcome |
| :--- | :--- | :--- | :--- |
| **Strict Prod Profile (7/7 `doctor`)** | `./scripts/run-prod-profile-e2e.sh` | Boot **`3.042 s`** (`<10 s`), `ipisd` RSS **`2.83 MiB`** (`<8 MiB`), custom non-snakeoil `PK`/`KEK`/`db` OVMF Secure Boot, deferred watchdog armed after LUKS2 `IBTPMv3` unseal and before System Cotes start (`fike/ibitus-os#215`), live RFC 8915 NTS sync (`ntpd-rs 1.9.0`), `ibctl doctor --profile prod` **`7/7 PASS (0 WAIVED)`**, zero dev flags, untrusted-key UKI rejected | **PASS** |
| **Live A/B Upgrade, Rollback & DR** | `./scripts/run-ab-dr-e2e.sh` | `v0.2.0 <-> v0.3.0` upgrade over `IBTPMv3` LUKS2, 3-fail `dm-verity` UEFI rollback (`<30 s`), and offline `IBESC1\0` unwrap + rootless LUKS2 decrypt (`60 s`) | **PASS** |
| **PoC-1 Soak (`accelerated`)** | `./scripts/run-poc1-soak.sh --profile accelerated` | **`100,000`** PQ-mTLS RPCs (**`60,320 rps`**, `0` err, `p50=255 us`, `p95=371 us`, **`p99=459 us`**, `p99.9=842 us`, `max=2,357 us`, `fd=15->14`, `rss=21,272->27,188 KiB`); **`1,000`** forced `SIGKILL` restarts (`0` fail, `fd=15->15`, `rss=20,536->20,640 KiB`); **`17,280`** atomic TLS rotations (`34` probes, `0` hs/rpc err, `fd=15->14`, `rss=20,272->21,012 KiB`) | **PASS** |
| **PoC-1 Soak (`timed-watcher`)** | `./scripts/run-poc1-soak.sh --profile timed-watcher` | **`1,000`** PQ-mTLS RPCs (`10,775 rps`, `p99=4,397 us`, `fd=15->15`); `10` restarts (`0` fail); **`12`** real-interval atomic rotations @ `5 s` (`60.031 s`, **`4,455`** live handshake probes, `0` err) *(prior Wave 6 run)* | **PASS** |
| **PoC-1 Functional Regression** | `./scripts/run-poc1-functional.sh` | Boot **`7.969 s`**, `ipisd` RSS **`2.00 MiB`**, `dm-verity` tamper aborted fail-closed, untrusted SPIFFE denied | **PASS** |
| **7-Cotis Dogfood Regression** | `./scripts/run-dogfood-e2e.sh` | Boot **`7.644 s`**, `ipisd` RSS **`2.48 MiB`**, `7/7` non-root Cotes, `lsm_denials=4`, `sysext` + OTA Slot B + TPM unseal + cross-reboot `ext4` | **PASS** |
| **v0.2.0 Substrate Regression** | `./scripts/run-v020-substrate-e2e.sh` | `uefi_attempts=4`, `slot_b_exhausted=ibitus-slot-b+0-3.efi`, `fallback_to_slot_a_api=20.379 s`, `verity_errors_logged=10`, Day-0 seed + `ntp-daemon` + LUKS2 | **PASS** |
| **LUKS2 / Maintenance / Installer / Kernel Caps / Sysext** | `./scripts/run-luks2-e2e.sh`, `run-maintenance-e2e.sh`, `run-installer-e2e.sh`, `run-kernel-caps-e2e.sh`, `run-sysext-e2e.sh --require-qemu` | All 5 passed (`luks2` `42 s` incl. `luks2 < watchdog < cotes` & `ResetNode` wipe, `maintenance` `15 s`, `installer` `27 s`, `kernel-caps` `3049 ms`, `sysext --require-qemu` `16 s`) | **PASS** |
| **Release ISO (`--require-release-keys`)** | `./scripts/build-release-images.sh --tag v0.3.0 --out out/release-images --offline --require-release-keys` | `11/11` deterministic image assets verified (`sbverify`, `veritysetup verify`; `13/13` total release assets in `package-release.sh` / `release.yml`), live Boot 1 `COMPLETE` + Boot 2 (`swtpm` restarted, LUKS2 TPM-unseal + watchdog + 7 Cotes) | **PASS** |

> **Soak Duration Honesty Note:** The `accelerated` profile exercises the full `17,280` rotation count (`24 h / 5 s`) using `SIGHUP` back-to-back, and `timed-watcher` exercises real `5 s` intervals across `60.031 s` (`12` rotations, `4,455` live handshake probes) via `oquenad`'s 1 s file watcher. The optional literal 24-hour wall-clock burn-in (`--profile full-24h`, `fike/monangar#45`) is deferred to **`v0.4.0`**:
> ```bash
> ./scripts/run-poc1-soak.sh --profile full-24h --report-json out/poc1-soak-full-24h.json
> ```

### Performance Impact of Control-Plane Fixes Discovered by Live Soaks

| Phase | `100,000` RPC Wall Time | Throughput | `p50` | `p99` | Root Cause Fixed |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Before `efivars` cache | Stalled (`>14 min` in `D` state) | — | — | — | `oquenad` read `efivars/SecureBoot-*` on every RPC (UEFI SMM `GetVariable` trap) |
| After `ibitus-os#203` (`OnceLock`) | `260.697 s` | `384 rps` | `41,753 us` | `43,178 us` | Missing `TCP_NODELAY` triggered Linux `40 ms` `TCP_DELACK_MIN` |
| After `quatiara#50` + `ibitus-os#204` (`TCP_NODELAY`) | **`1.589 s`** | **`62,921 rps`** | **`248 us`** | **`397 us`** | **164× faster** (`p99` 38× below `<15 ms` gate) |

## Benchmark & Gate Verification Checklist

1. [ ] Confirm `/dev/kvm`, OVMF, `swtpm`, `musl-gcc`, and sibling `../ibitus-os` (`v0.3.0`) via `./toolchain/check-host-deps.sh`.
2. [ ] Validate fast offline invariants and machine-readable thresholds (`poc1-gate.toml`): `./scripts/verify.sh --strict`.
3. [ ] Run `./scripts/run-prod-profile-e2e.sh` and `./scripts/run-poc1-soak.sh --profile accelerated` (plus `--profile timed-watcher` when testing file-watcher reload latency) on a quiet host (`scaling_governor=performance`).
4. [ ] Record hardware/kernel/commit provenance alongside any updated `p50`/`p95`/`p99`/`p99.9`/`max` measurements.
