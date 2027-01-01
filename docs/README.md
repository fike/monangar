# Monangar Build & PoC Harness Documentation

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** owns the immutable Linux `6.12+` KSPP kernel build, static `musl` `ntpd-rs` NTS time daemon, deterministic EROFS + `dm-verity` rootfs and `sysext` packing, rootless signed `systemd-boot` + UKI + 8 GiB GPT A/B disk assembly, and QEMU/KVM + OVMF + `swtpm` functional test scripts for **IbitusOS** (an immutable, zero-root, API-first distributed server OS without SSH or host shells).

New to the project? Start with [IbitusOS in 5 Minutes](https://fike.github.io/ibitus-os/docs/tutorials/ibitusos-in-5-minutes.html), or jump to the source guides in [`ibitus-os/docs/`](https://github.com/fike/ibitus-os/blob/main/docs/README.md): [`quickstart-poc1.md`](https://github.com/fike/ibitus-os/blob/main/docs/tutorials/quickstart-poc1.md), [`reproducible-uki-erofs-images.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/reproducible-uki-erofs-images.md), and [`poc-gates-and-status.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/poc-gates-and-status.md).

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./assets/boot-chain-immutable-ab.svg)

## Script Inventory

| Script | Dry-Run Support | Purpose |
| :--- | :--- | :--- |
| [`../scripts/build-kernel.sh`](../scripts/build-kernel.sh) | `--dry-run`, `--profile monolithic\|signed-modules` | Verifies Linux `6.12.121` SHA-256 against `kernel.org/sha256sums.asc`, merges `kernel/linux-6.12-kspp.config` (plus `linux-6.12-kspp-signed-modules.config` with `IBITUS_MODULE_SIGNING_KEY` when `signed-modules`), enforces KSPP Kconfig invariants, and builds `bzImage` (**online** download) |
| [`../scripts/build-ntpd-rs.sh`](../scripts/build-ntpd-rs.sh) | `--dry-run` | Verifies pinned `ntpd-rs` `v1.9.0` SHA-256 (`image/ntpd-rs.sha256`) and cross-compiles static-pie `musl` `ntp-daemon` and `ntp-ctl` (NTS enabled; **online** download) |
| [`../scripts/build-erofs-verity.sh`](../scripts/build-erofs-verity.sh) | `--dry-run` | Rejects SUID/SGID or shells in staged rootfs, builds deterministic `zstd` EROFS + SHA-256 `dm-verity` hash tree, verifies integrity, and emits `ibitus-rootfs.verity.env` (**offline**) |
| [`../scripts/build-sysext.sh`](../scripts/build-sysext.sh) | `--dry-run` | Requires **Python 3.14** (`compression.zstd`). Flags: `--name`, `--version`, `--src-dir`, `--signing-key`, `--key-id`, `--out-dir`, `--os-version`, `--kernel-cert` (mandatory if any `.ko*`), `--source-date-epoch`. Emits 7 files: `<name>.{erofs,verity,roothash,verity.env,sig,raw.sig,manifest.json}` (**offline**) |
| [`../scripts/build-uki-disk.sh`](../scripts/build-uki-disk.sh) | `--dry-run` | Assembles signed `systemd-boot` + Slot A/B UKIs (`--day0-seed`, `--slot-b-tries`, `--extra-cmdline` default QEMU SLIRP IP) embedding `PARTUUID` `dm-mod.create="verity-root,..."` and writes `ESP`, `root-{a,b}`, `verity-{a,b}`, and optional `ext4` (`--format-state`, `--state-seed-dir`) or LUKS2 (`--luks-keyfile`, PBKDF2 1000-iter CI KDF) into an 8 GiB A/B GPT image (**offline**) |
| [`../scripts/run-qemu-poc1.sh`](../scripts/run-qemu-poc1.sh) | `--dry-run`, `--allow-reboot` | Launches `swtpm` TPM 2.0 CRB + QEMU/KVM (`q35,smm=on,accel=kvm`) with writable per-run `OVMF_VARS.fd`, optional `--smbios-seed` / `--watchdog`, `virtio-rng-pci`, and user-mode port forwarding (**offline**) |
| [`../scripts/run-poc1-functional.sh`](../scripts/run-poc1-functional.sh) | `--dry-run` | End-to-end PoC-1 test: builds kernel + static-pie musl `ipisd`/`oquenad` + host `ibctl`, boots VM, asserts `boot < 10 s`, `ipisd_rss < 8 MiB`, `dm_verity_enforced`, `tpm_ready`, `tecus` saga commit, and Cedar default-deny |
| [`../scripts/run-dogfood-e2e.sh`](../scripts/run-dogfood-e2e.sh) | `--dry-run` | Full 6-System-Cotis Dogfood E2E test with `--format-state` `ext4` on `/dev/vda6`, TPM/Factotum, Netlink, Tier 1 `ibitus-cotis-probe`, inspect bundle, and live `ibctl node reboot` cross-reboot state check |
| [`../scripts/run-v020-substrate-e2e.sh`](../scripts/run-v020-substrate-e2e.sh) | `--dry-run` | End-to-end `v0.2.0` (`#6`) substrate test: static `musl` `ntpd-rs`, Day-0 seed, SMBIOS OEM, `i6300esb` watchdog, live `systemd-boot` 3-fail Slot B -> Slot A rollback, and rootless LUKS2 state header verification |
| [`../scripts/run-sysext-e2e.sh`](../scripts/run-sysext-e2e.sh) | `--dry-run` | Functional negative audit tests, build reproducibility, signed `.ko`/`.ko.zst` CMS check, and QEMU/KVM + OVMF Secure Boot + `swtpm` read-only EROFS + `dm-verity` `sysext` E2E verification |
| [`../scripts/run-kernel-caps-e2e.sh`](../scripts/run-kernel-caps-e2e.sh) | `--dry-run` | Boots the built Linux `6.12.121` kernel under QEMU/KVM + OVMF Secure Boot + `swtpm` with virtual NVMe and VirtIO-SCSI disks, asserting BTF, `bpffs`, `overlay`, `NETLINK_ROUTE` (`veth`/bond/VLAN/bridge/VRF), `XFS`, PSI, cgroup v2, lockdown `[integrity]`, `io_uring_disabled=2`, zero shell, and Landlock ABI |
| [`../scripts/build-release-images.sh`](../scripts/build-release-images.sh) | `--dry-run`, `--offline`, `--require-uefi-key` | Stages strict production 7-Cotis rootfs (zero dev escape hatches, zero snakeoil), validates zero test Cargo features, builds deterministic EROFS/`dm-verity`, Pass 1/Pass 2 signed Slot A/B UKIs, RFC 6979 `pcr-policy.json`, `disk-x86_64.img.zst`, and installer UKI/ISO/iPXE media (11 verified assets) |
| [`../scripts/package-release.sh`](../scripts/package-release.sh) | `--dry-run`, `--verify`, `--factory-only`, `--sign-local` | Packages deterministic `monangar-${TAG}-factory.tar.gz`, 11 reproducible OS image/UKI/ISO assets (via `build-release-images.sh` unless `--factory-only`), CycloneDX 1.6 SBOM/VEX, and `SHA256SUMS.txt`. Plane 1 (local/Sumex): keyed `COSIGN_KEY` + `cosign verify-blob --key` self-verification (`--sign-local` / `--publish`). Plane 2 (GitHub Actions `.github/workflows/release.yml`): keyless Sigstore Fulcio/OIDC + `gh attestation verify` SLSA Build Provenance |
| [`../scripts/run-scorecard.sh`](../scripts/run-scorecard.sh) | `--dry-run`, `--offline` | Runs local OpenSSF Scorecard checks (native `scorecard` or pinned container digest) and compares against published API scores on `scheduled` runs |
| [`../scripts/upload-sarif.sh`](../scripts/upload-sarif.sh) | `--dry-run`, `--optional` | Uploads gzip+base64 Uirapia SARIF 2.1.0 results directly to GitHub Code Scanning via REST API on Sumex `post_merge` runs |
| [`../image/verify-manifest.sh`](../image/verify-manifest.sh) | *(always fast)* | Enforces kernel Kconfig, `.cmdline`, A/B partition labels, and forbidden binary invariants |

## Benchmark & Acceptance Criteria

PoC-1 Boot & RPC thresholds plus the 6-System-Cotis Dogfood MVP flow (persistent `ext4` `/var/lib/ibitus` across warm reboot) are verified in QEMU/KVM + OVMF + `swtpm`; remaining hardware/VMM/eBPF PoC-2..5 gates below define planned Phase 2–3 criteria:

- [Benchmark Methodology & Protocol](../benchmarks/README.md)
- [PoC-1 Machine-Readable Gate Thresholds](../benchmarks/poc1-gate.toml)
