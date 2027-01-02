# Monangar

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** *(from Old Tupi **monhangara** — **"maker / builder"**)* is the reproducible kernel, **UKI** (Unified Kernel Image — signed kernel + command line), deterministic **EROFS** + **`dm-verity`** (read-only compressed filesystem with SHA-256 block-level integrity verification) image factory, and empirical QEMU/KVM harness for **IbitusOS** under **Apache-2.0**.

> **What is IbitusOS?** An immutable, zero-root, API-first distributed server operating system with no SSH daemon, host shell, or mutable package manager—all administration happens over post-quantum TLS 1.3 mTLS gRPC APIs.

- **Portal:** [https://fike.github.io/ibitus-os/](https://fike.github.io/ibitus-os/) · **5-Min Intro:** [IbitusOS in 5 Minutes](https://fike.github.io/ibitus-os/docs/tutorials/ibitusos-in-5-minutes.html) · **Docs Portal:** [https://fike.github.io/ibitus-os/docs/](https://fike.github.io/ibitus-os/docs/)
- **v0.3.0 Release:** [`fike/monangar` `v0.3.0`](https://github.com/fike/monangar/releases/tag/v0.3.0) · **End-to-End Install:** [`download-verify-and-install.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/download-verify-and-install.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/download-verify-and-install.html)) · **Day-2 Ops:** [`day2-node-operations.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/day2-node-operations.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/day2-node-operations.html)) · **Known Issues:** [`known-issues-and-limitations.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/known-issues-and-limitations.md) ([HTML](https://fike.github.io/ibitus-os/docs/reference/known-issues-and-limitations.html))
- **Local Docs:** [`docs/README.md`](./docs/README.md) · **Benchmark Protocol:** [`benchmarks/README.md`](./benchmarks/README.md)

---

## Measured Immutable Boot Flow

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./docs/assets/boot-chain-immutable-ab.svg)

## `v0.3.0` Published Release Assets, Download & Verification

All **15 signed assets** for `monangar` `v0.3.0` are published on GitHub Releases at [`https://github.com/fike/monangar/releases/tag/v0.3.0`](https://github.com/fike/monangar/releases/tag/v0.3.0) (direct download base: `https://github.com/fike/monangar/releases/download/v0.3.0/<asset>`):

| Asset | Purpose |
| :--- | :--- |
| `monangar-v0.3.0-disk-x86_64.img.zst` | `zstd`-compressed 8 GiB GPT A/B disk image (`--prod-profile`: `--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-installer-x86_64.iso` | UEFI El Torito unattended bare-metal installer ISO (`x86_64` UEFI-only) |
| `monangar-v0.3.0-installer-x86_64.efi` | Signed UEFI unattended installer UKI (`ibitus-install`) |
| `monangar-v0.3.0-installer-x86_64.ipxe` | iPXE chain script (`${base-url}` defaults to `https://boot.ibitus.internal/v0.3.0`) |
| `monangar-v0.3.0-slot-a.efi` | Signed Slot A UKI (`--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-slot-b.efi` | Signed Slot B UKI (`--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-rootfs.erofs` | Deterministic `zstd` EROFS read-only root filesystem |
| `monangar-v0.3.0-rootfs.verity` | SHA-256 `dm-verity` Merkle hash tree |
| `monangar-v0.3.0-rootfs.verity.env` | `DATA_BLOCKS`, `NUM_SECTORS`, `ROOT_HASH`, `SALT`, and `HASH_START_BLOCK` metadata |
| `monangar-v0.3.0-pcr-policy.json` | RFC 6979 ECDSA P-256 `IBTPMv3` `PolicyAuthorize` bundle (`key_id: "ibitus-release-v0.3.0"`, `authorized_pcrs: [11]`, entries `slot-a` and `slot-b`) |
| `monangar-v0.3.0-uefi-signing.crt` | Public UEFI Secure Boot `db` X.509 signing certificate (PEM) |
| `monangar-v0.3.0-factory.tar.gz` | Deterministic image factory scripts, kernel/image configs, and storage-utils archive |
| `monangar-v0.3.0.cdx.json` | CycloneDX 1.6 SBOM + OpenVEX document |
| `SHA256SUMS.txt` | SHA-256 checksums for all 13 `monangar-v0.3.0*` assets |
| `SHA256SUMS.txt.sigstore.json` | Keyless Sigstore Cosign verification bundle for `SHA256SUMS.txt` |

### Download & Verify Release Assets

```bash
# Option A: Download all 15 release assets with GitHub CLI
gh release download v0.3.0 -R fike/monangar -D ./monangar-v0.3.0
cd ./monangar-v0.3.0

# Option B: Download selected files with curl
curl --proto '=https' --tlsv1.2 -fsSLO \
  https://github.com/fike/monangar/releases/download/v0.3.0/SHA256SUMS.txt \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/SHA256SUMS.txt.sigstore.json \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-uefi-signing.crt \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-pcr-policy.json \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-installer-x86_64.iso

# 1. Verify keyless Sigstore Cosign bundle over SHA256SUMS.txt
cosign verify-blob \
  --bundle SHA256SUMS.txt.sigstore.json \
  --certificate-identity "https://github.com/fike/monangar/.github/workflows/release.yml@refs/tags/v0.3.0" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  SHA256SUMS.txt

# 2. Verify SHA-256 checksums (pass --ignore-missing if you downloaded a subset via curl)
sha256sum -c SHA256SUMS.txt
# sha256sum -c --ignore-missing SHA256SUMS.txt

# 3. Verify SLSA Build Provenance attestations on published monangar-v0.3.0* assets
gh attestation verify monangar-v0.3.0-uefi-signing.crt --repo fike/monangar
gh attestation verify monangar-v0.3.0-pcr-policy.json --repo fike/monangar
gh attestation verify monangar-v0.3.0-installer-x86_64.iso --repo fike/monangar

# 4. Verify UEFI PE Authenticode signatures on UKIs, dm-verity rootfs, and PCR policy metadata
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-installer-x86_64.efi
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-slot-a.efi
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-slot-b.efi

ROOT_HASH="$(awk -F= '/^ROOT_HASH=/{print $2; exit}' monangar-v0.3.0-rootfs.verity.env)"
veritysetup verify monangar-v0.3.0-rootfs.erofs monangar-v0.3.0-rootfs.verity "${ROOT_HASH}"

python3 -m json.tool monangar-v0.3.0-pcr-policy.json
```

### Install/Boot Paths & `v0.3.0` Caveats

- **Secure Boot `db` enrollment (`monangar-v0.3.0-uefi-signing.crt`):** Convert the PEM certificate to DER (`openssl x509 -in monangar-v0.3.0-uefi-signing.crt -outform DER -out uefi-signing.der`) and enroll it into UEFI `db` via physical firmware Setup or OVMF Device Manager / `virt-fw-vars`. Note that `./scripts/enroll-ovmf-vars.sh` generates fresh local RSA-2048 test `PK`/`KEK`/`db` keys for local E2E runs rather than enrolling `monangar-v0.3.0-uefi-signing.crt`.
- **Unattended ISO (`monangar-v0.3.0-installer-x86_64.iso`):** Write to USB with `sudo dd if=monangar-v0.3.0-installer-x86_64.iso of=/dev/sdX bs=4M status=progress conv=fsync` and boot in UEFI mode with TPM 2.0 CRB enabled. **Destructive wipe warning:** `ibitus-install` runs unattended with no confirmation prompt and immediately overwrites the first non-removable disk `>= 5 GiB` (`nvme*` > `vd*` > `sd*`); detach any disk holding data you want to preserve before booting.
- **Network PXE / iPXE (`monangar-v0.3.0-installer-x86_64.ipxe` + `.efi`):** Host both files over HTTP/HTTPS (default `${base-url}` is `https://boot.ibitus.internal/v0.3.0`; set `${base-url}` in DHCP/iPXE before chaining `.ipxe`).
- **Raw disk image (`monangar-v0.3.0-disk-x86_64.img.zst`):** Decompress via `zstd -d monangar-v0.3.0-disk-x86_64.img.zst -o ibitus-disk.img`. Because `disk-x86_64.img.zst` ships with `--prod-profile` (`--require-luks2 --require-watchdog`) and an unformatted `state` partition (partition 6) without `state-luks.sealed` (TPM2 sealing is bound to the target host TPM), blank hosts should use `installer-x86_64.iso`/`.ipxe` or pre-provision LUKS2/TPM2 state via `build-uki-disk.sh`.
- **Generic release `system-cotes.toml` & builder caveats:**
  - The generic `v0.3.0` release rootfs configures `oquenad` in `system-cotes.toml` for steady-state mTLS without `--allow-maintenance-mode` or baked `day0-seed.json`; use `scripts/build-installer-media.sh --day0-seed` (or `--allow-maintenance-mode`) when deploying Day-0 Maintenance Mode or custom PKI.
  - `scripts/build-sysext.sh` and `scripts/build-uki-disk.sh` default `--os-version` to `0.2.0` (pass `--os-version 0.3.0`); `scripts/build-sysext.sh` requires Python `3.14+` (`compression.zstd`).
  - Live QEMU/KVM E2E scripts require `x86_64` `/dev/kvm`; `run-prod-profile-e2e.sh` enforces `IBITUS_PROD_MAX_BOOT_SECS=10.0` (`20.0` in nested-KVM CI), and QEMU `hostfwd` polling introduces a 5 s staircase jump in `run-poc1-functional.sh` / `run-dogfood-e2e.sh` if guest startup crosses `5.0 s`.
- **Continue in `ibitus-os`:** Follow [`download-verify-and-install.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/download-verify-and-install.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/download-verify-and-install.html)), [`day2-node-operations.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/day2-node-operations.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/day2-node-operations.html)), and [`known-issues-and-limitations.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/known-issues-and-limitations.md) ([HTML](https://fike.github.io/ibitus-os/docs/reference/known-issues-and-limitations.html)).

## Choose Your Path

| Path | Best For | Requires |
| :--- | :--- | :--- |
| **Offline dry-runs (`./scripts/verify.sh --strict`)** | PR review, CI, machines without KVM | Bash, `shellcheck`, `uirapia` (optional) |
| **Containerized builder (`toolchain/Dockerfile`)** | Reproducible kernel/EROFS builds without host clutter | Podman or Docker (`USER ibitus`, non-root) |
| **Live KVM VM (`run-poc1-functional.sh`, etc.)** | Full boot, `dm-verity`, TPM2, rollback & `sysext` tests | `/dev/kvm`, OVMF, `swtpm`, sibling `../ibitus-os`, Python 3.14 (for `sysext`) |

### Pipeline Dependency Order

`build-kernel.sh` (`--profile monolithic|signed-modules`) + `build-ntpd-rs.sh` + `build-storage-utils.sh` → `build-erofs-verity.sh` → `build-uki-disk.sh` (`--os-version 0.3.0`, `--day0-seed`, `--slot-b-tries`, `--luks-keyfile`, `--prod-profile`) → `build-installer-media.sh` → `build-release-images.sh` (**11** reproducible OS/UKI/ISO/policy/cert assets) / `package-release.sh` (**13** `monangar-<TAG>*` release assets including factory tarball & CycloneDX 1.6 SBOM/VEX + `SHA256SUMS.txt`). Extensions run separately via `build-sysext.sh` (**Python 3.14** `compression.zstd`, pass **`--os-version 0.3.0`** to override its `0.2.0` default, mandatory `--kernel-cert` for `.ko*`).

### Online vs. Offline Script Boundary

| Mode | Scripts | Network Behavior |
| :--- | :--- | :--- |
| **Online (downloads inputs)** | `build-kernel.sh`, `build-ntpd-rs.sh`, `package-release.sh` *(without `--offline`)* | Downloads PGP/SHA-256-pinned tarballs from `kernel.org` / upstream crates or syncs Uirapia advisories |
| **Fully Offline** | `image/verify-manifest.sh`, `build-storage-utils.sh`, `build-erofs-verity.sh`, `build-uki-disk.sh`, `build-installer-media.sh`, `build-sysext.sh`, `enroll-ovmf-vars.sh`, `run-*.sh` | Zero outbound network access required (once `cache/` and Cargo dependencies are staged) |

## Verified Capabilities (`v0.3.0`)

- **Kernel Hardening (`kernel/linux-6.12-kspp.config`, `scripts/build-kernel.sh`):** Downloads and verifies PGP + SHA-256 checksums against `cdn.kernel.org`, merges KSPP flags (`CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y`, `CONFIG_EROFS_FS=y`, `CONFIG_DM_VERITY=y`, `CONFIG_DM_INIT=y`, legacy cgroup v1 symbols unset + `cgroup_no_v1=all`), enables the Kubernetes/Cilium/CSI profile (`CONFIG_DEBUG_INFO_BTF=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_PSI=y`, `veth`/bridge/VLAN/VXLAN/Geneve/bonding/VRF/`nftables`, NVMe multipath, VirtIO-SCSI, `XFS`; signed `.ko` modules in `--profile signed-modules`), removes DRM/sound/Bluetooth/wireless drivers, and compiles Linux `6.12.121` (`pahole` required for BTF).
- **Hardened Static-PIE Storage Utilities (`tools/storage-utils/`, `scripts/build-storage-utils.sh`):** Compiles `veritysetup`, `ibitus-dm-crypt`, `losetup`, `blkdiscard`, and `ibitus-partprobe` as static-PIE `musl` binaries hardened against `uint64_t` overflow, DM parameter injection, symlink races, alignment UB, and `EINTR`. Audited by **CodeQL `c-cpp`** and packaged in the factory tarball (`tools/`).
- **Signed Static `ntpd-rs` NTS Time Sync (`scripts/build-ntpd-rs.sh`):** Verifies pinned `ntpd-rs` `v1.9.0` SHA-256 checksums (`image/ntpd-rs.sha256`) and cross-compiles static-pie `musl` `ntp-daemon` (supervised as the 7th System Cotis) and `ntp-ctl` (invoked periodically by `arond`) with Network Time Security (NTS) enabled.
- **Rootless Zero-Shell Image Assembly & Release Media (`scripts/build-erofs-verity.sh`, `scripts/build-uki-disk.sh`, `scripts/build-installer-media.sh`, `scripts/build-release-images.sh`):** Enforces full `system_cotes` binary parity (zero legacy `asoium`, zero `ibitus-cotis-probe` in production rootfs, zero SUID/SGID or shells), packs deterministic `zstd` EROFS + `dm-verity`, signs `systemd-boot` and Slot A/B UKIs with custom non-snakeoil PK/KEK/db keys (`enroll-ovmf-vars.sh`), builds unattended bare-metal installer media (`ibitus-installer.{efi,iso,ipxe}`), and emits **11 deterministic image assets** (or **13 total release assets** via `package-release.sh` / `.github/workflows/release.yml`: factory tarball, CycloneDX 1.6 SBOM/VEX, rootfs EROFS/verity/env, Slot A/B UKIs, disk `zst`, installer EFI/ISO/iPXE, `pcr-policy.json`, and `uefi-signing.crt`) under `--require-release-keys`.
- **10/10 Live QEMU/KVM E2Es + Accelerated Soak + GitHub Actions `KVM E2E Suite`:**
  - `run-prod-profile-e2e.sh` (bare-metal KVM, strict `< 10.0 s` default): **`boot=3.042 s`**, **`ipisd_rss=2.83 MiB`**, custom non-snakeoil Secure Boot, deferred watchdog ordering (`luks2 < watchdog < started 7 System Cotes`), `ibctl doctor --profile prod` **`7/7 PASS (0 WAIVED)`**, and untrusted UKI rejected. *(Shared nested-KVM `ubuntu-latest` CI in `.github/workflows/kvm-e2e.yml` runs the 6 core KVM E2E suites and overrides only `IBITUS_PROD_MAX_BOOT_SECS=20.0`.)*
  - `run-poc1-functional.sh` (`7.969 s` / `2.00 MiB`), `run-dogfood-e2e.sh` (`7.644 s` / `2.48 MiB`, `7/7` Cotes), `run-v020-substrate-e2e.sh` (3-fail UEFI rollback + Day-0 + `ntp-daemon` + LUKS2), `run-luks2-e2e.sh` (`IBTPMv3` TPM-unseal + `luks2 < watchdog < cotes` + delegated `ResetNode` wipe), `run-maintenance-e2e.sh` (Day-0 Maintenance Mode), `run-installer-e2e.sh` (blank-NVMe unattended install + Boot 2), `run-kernel-caps-e2e.sh` (`3049 ms`), `run-sysext-e2e.sh --require-qemu`, and `run-ab-dr-e2e.sh` (`v0.2.0 <-> v0.3.0` upgrade, 3-fail rollback & offline `IBESC1\0` DR).
  - `run-poc1-soak.sh --profile accelerated`: **`100,000` RPCs** (`0` err, **`60,320 rps`**, `p99=459 us`, `p99.9=842 us`), **`1,000` `SIGKILL` restarts** (`0` fail), **`17,280` TLS rotations** (`0` err), plus `timed-watcher` (`12×5 s` / `4,455` probes, `0` err). Optional literal 24-hour burn-in (`--profile full-24h`) is deferred to `v0.4.0`.
  - Release ISO (`--tag v0.3.0 --offline --require-release-keys`): **11/11** image assets (**13/13** release assets in `release.yml` via `package-release.sh`), Boot 1 `COMPLETE` + Boot 2 (clean `swtpm` restart, LUKS2 TPM-unseal + watchdog + 7 Cotes).

## Release Workflow & Secrets (`.github/workflows/release.yml`)

Tag pushes (`v*`) and `workflow_dispatch` (default `tag: "v0.3.0"`) run `./scripts/verify.sh --strict`, `./scripts/release-check.sh --tag "$RELEASE_TAG" --skip-verify`, and `package-release.sh` inside `monangar-toolchain:release`, then publish SLSA Build Provenance + keyless Sigstore Cosign signatures over `SHA256SUMS.txt`. Tag pushes enforce `--require-release-keys` (failing closed if any of the 3 secrets below are unset) and require these 3 GitHub Actions repository secrets:

| Secret | Format / Algorithm | Mounted Inside Container | Purpose |
| :--- | :--- | :--- | :--- |
| `IBITUS_UEFI_KEY_PEM` | RSA-4096 PKCS#8 PEM private key (non-snakeoil) | `IBITUS_UEFI_KEY` | Signs `systemd-bootx64.efi`, `slot-{a,b}.efi`, and `installer-x86_64.efi` (`sbsign`) |
| `IBITUS_UEFI_CERT_PEM` | Matching X.509 certificate PEM (non-snakeoil) | `IBITUS_UEFI_CERT` | Embedded in `uefi-signing.crt` and verified via `sbverify` |
| `IBITUS_PCR_POLICY_KEY_DER_B64` | Base64-encoded ECDSA `prime256v1` PKCS#8 DER key | `IBITUS_PCR_POLICY_KEY_DER` | Signs `pcr-policy.json` (`IBTPMv3` `TPM2_PolicyAuthorize`, RFC 6979) |

See [`key-management-rotation-and-loss.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/key-management-rotation-and-loss.md) for key creation, non-snakeoil validation, rotation, and loss/compromise recovery playbooks.

---

## Repository Map

| Path | Responsibility |
| :--- | :--- |
| [`kernel/`](./kernel) | Hardened Linux `6.12+` LTS KSPP fragment (`linux-6.12-kspp.config`) and immutable `.cmdline` |
| [`image/`](./image) | 8 GiB A/B GPT layout (`partitions-ab.sfdisk`), rootfs invariant manifest (`rootfs-manifest.toml`), `ntpd-rs.sha256`, and verifier |
| [`tools/`](./tools) | Hardened static-PIE C11 storage utilities (`tools/storage-utils/`: `veritysetup`, `ibitus-dm-crypt`, `losetup`, `blkdiscard`, `ibitus-partprobe`) |
| [`scripts/`](./scripts) | Image builders (`build-*.sh`, `enroll-ovmf-vars.sh`, `package-release.sh`), 10 QEMU/KVM E2E suites, `run-poc1-soak.sh`, unit tests (`test-*.sh`), and CI helpers |
| [`toolchain/`](./toolchain) | Non-root container `Dockerfile` (`USER ibitus`) and host dependency detector (`check-host-deps.sh`) |
| [`benchmarks/`](./benchmarks) | Rigorous benchmark methodology, empirical results, and machine-readable PoC-1 Go/No-Go gates (`poc1-gate.toml`) |
| [`docs/`](./docs/README.md) | Script & partition documentation index linking cleanly to the main Diátaxis portal |

---

## Quick Start & Quality Gates

### Operator & Contributor Checklist

1. [ ] **Pre-PR verification:** Run `./scripts/verify.sh --strict` (SPDX headers, `bash -n`, `shellcheck`, multi-agent harness parity, manifest verification, unit tests including `test-storage-utils.sh --strict`, all `--dry-run` checks, and `uirapia scan . --git-history=auto`).
2. [ ] **Pre-release verification:** Run `./scripts/release-check.sh --tag v0.3.0` (add `--skip-verify` if `verify.sh --strict` just passed).
3. [ ] **Building `v0.3.0` extensions or disk images directly:** Pass `--os-version 0.3.0` to `build-sysext.sh` and `build-uki-disk.sh` (both default `--os-version` to `0.2.0` in code; `build-release-images.sh --tag v0.3.0` sets `0.3.0` automatically).
4. [ ] **Live KVM validation (requires `/dev/kvm`, OVMF, `swtpm`, and sibling `../ibitus-os`):** Run the 10 E2E suites and `./scripts/run-poc1-soak.sh --profile accelerated`.
5. [ ] **Signed commits:** Follow [`CONTRIBUTING.md`](./CONTRIBUTING.md) and commit locally with DCO + SSH signature (`git commit -s -S`).

```bash
# Recommended unified pre-PR and pre-release gates:
./scripts/verify.sh --strict
./scripts/release-check.sh --tag v0.3.0 --skip-verify

# Or run individual offline checks:
./toolchain/check-host-deps.sh
./image/verify-manifest.sh
./scripts/test-rootfs-audit.sh
./scripts/test-common-and-repro.sh
./scripts/test-storage-utils.sh --strict
bash -n image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh scripts/lib/*.sh
shellcheck -x -P SCRIPTDIR image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh scripts/lib/*.sh
./scripts/build-kernel.sh --dry-run
./scripts/build-ntpd-rs.sh --dry-run
./scripts/build-storage-utils.sh --dry-run
./scripts/build-erofs-verity.sh --dry-run
./scripts/build-sysext.sh --dry-run --os-version 0.3.0
./scripts/build-uki-disk.sh --dry-run --os-version 0.3.0
./scripts/build-installer-media.sh --dry-run
./scripts/build-release-images.sh --dry-run --tag v0.3.0
./scripts/package-release.sh --dry-run --tag v0.3.0
./scripts/test-sync-agents.sh
uirapia scan . --git-history=auto

# Run all 10 live QEMU/KVM + OVMF + swtpm E2E suites + accelerated soak (requires sibling ../ibitus-os):
./scripts/run-poc1-functional.sh
./scripts/run-dogfood-e2e.sh
./scripts/run-v020-substrate-e2e.sh
./scripts/run-luks2-e2e.sh
./scripts/run-maintenance-e2e.sh
./scripts/run-installer-e2e.sh
./scripts/run-kernel-caps-e2e.sh
./scripts/run-sysext-e2e.sh --require-qemu
./scripts/run-prod-profile-e2e.sh
./scripts/run-ab-dr-e2e.sh
./scripts/run-poc1-soak.sh --profile accelerated
```

Automated gates live in [`.sumex/pipeline.ts`](./.sumex/pipeline.ts) with AppSec policy in [`uirapia.toml`](./uirapia.toml).

## License

Licensed under the [Apache License, Version 2.0](./LICENSE). See [`NOTICE`](./NOTICE), [`SECURITY.md`](./SECURITY.md), [`GOVERNANCE.md`](./GOVERNANCE.md), and [`AGENTS.md`](./AGENTS.md).
