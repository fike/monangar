# Monangar Build & PoC Harness Documentation

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** owns the immutable Linux `6.12.121` KSPP kernel build, static `musl` `ntpd-rs` (`v1.9.0`) NTS time daemon, static-PIE C11 storage utilities, deterministic EROFS + `dm-verity` rootfs and `sysext` packing, rootless signed `systemd-boot` + UKI + 8 GiB GPT A/B disk + unattended installer ISO/iPXE assembly, and QEMU/KVM + OVMF + `swtpm` functional test scripts for **IbitusOS** (an immutable, zero-root, API-first distributed server OS without SSH or host shells).

New to the project? Start with [IbitusOS in 5 Minutes](https://fike.github.io/ibitus-os/docs/tutorials/ibitusos-in-5-minutes.html), or jump to the source guides in [`ibitus-os/docs/`](https://github.com/fike/ibitus-os/blob/main/docs/README.md):

- **End-to-End `v0.3.0` Guides (`ibitus-os`):**
  - **Download, Verify & Install:** [`download-verify-and-install.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/download-verify-and-install.md) ([Docs Portal HTML](https://fike.github.io/ibitus-os/docs/how-to/download-verify-and-install.html))
  - **Day-2 Operations:** [`day2-node-operations.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/day2-node-operations.md) ([Docs Portal HTML](https://fike.github.io/ibitus-os/docs/how-to/day2-node-operations.html))
  - **Known Issues & Limitations (`v0.3.0`):** [`known-issues-and-limitations.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/known-issues-and-limitations.md) ([Docs Portal HTML](https://fike.github.io/ibitus-os/docs/reference/known-issues-and-limitations.html))
- **Tutorials & How-To:** [`quickstart-poc1.md`](https://github.com/fike/ibitus-os/blob/main/docs/tutorials/quickstart-poc1.md), [`reproducible-uki-erofs-images.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/reproducible-uki-erofs-images.md), [`open-source-release-and-governance.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/open-source-release-and-governance.md)
- **Key Management, Rotation & Loss Recovery (`v0.3.0`):** [`key-management-rotation-and-loss.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/key-management-rotation-and-loss.md) ([Docs Portal HTML](https://fike.github.io/ibitus-os/docs/how-to/key-management-rotation-and-loss.html))
- **Reference:** [`poc-gates-and-status.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/poc-gates-and-status.md)

![IbitusOS Measured Immutable Boot Chain and 8 GiB GPT A/B Layout](./assets/boot-chain-immutable-ab.svg)

## `v0.3.0` Published Release Assets, Download & Verification

All **15 signed assets** for `monangar` `v0.3.0` are published at [`https://github.com/fike/monangar/releases/tag/v0.3.0`](https://github.com/fike/monangar/releases/tag/v0.3.0) (direct download URL pattern: `https://github.com/fike/monangar/releases/download/v0.3.0/<asset>`):

| Asset | Role |
| :--- | :--- |
| `monangar-v0.3.0-disk-x86_64.img.zst` | `zstd`-compressed 8 GiB GPT A/B disk image (`--prod-profile`: `--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-installer-x86_64.iso` | UEFI El Torito unattended bare-metal installer ISO (`x86_64` UEFI-only) |
| `monangar-v0.3.0-installer-x86_64.efi` | Signed UEFI unattended installer UKI (`ibitus-install`) |
| `monangar-v0.3.0-installer-x86_64.ipxe` | iPXE chain script (`${base-url}` defaults to `https://boot.ibitus.internal/v0.3.0`) |
| `monangar-v0.3.0-slot-a.efi` | Signed Slot A UKI (`--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-slot-b.efi` | Signed Slot B UKI (`--require-luks2 --require-watchdog`) |
| `monangar-v0.3.0-rootfs.erofs` | Deterministic `zstd` EROFS read-only root filesystem |
| `monangar-v0.3.0-rootfs.verity` | SHA-256 `dm-verity` Merkle hash tree |
| `monangar-v0.3.0-rootfs.verity.env` | `DATA_BLOCKS`, `NUM_SECTORS`, `ROOT_HASH`, `SALT`, `HASH_START_BLOCK` |
| `monangar-v0.3.0-pcr-policy.json` | RFC 6979 ECDSA P-256 `IBTPMv3` `PolicyAuthorize` bundle (`key_id: "ibitus-release-v0.3.0"`, `authorized_pcrs: [11]`, entries `slot-a`, `slot-b`) |
| `monangar-v0.3.0-uefi-signing.crt` | Public UEFI Secure Boot `db` X.509 signing certificate (PEM) |
| `monangar-v0.3.0-factory.tar.gz` | Deterministic image factory scripts, configs, and C11 storage utilities |
| `monangar-v0.3.0.cdx.json` | CycloneDX 1.6 SBOM + OpenVEX document |
| `SHA256SUMS.txt` | SHA-256 checksums for all 13 `monangar-v0.3.0*` assets |
| `SHA256SUMS.txt.sigstore.json` | Keyless Sigstore Cosign bundle for `SHA256SUMS.txt` |

### Download & Verify Commands

```bash
# Download all 15 release assets via gh CLI:
gh release download v0.3.0 -R fike/monangar -D ./monangar-v0.3.0
cd ./monangar-v0.3.0

# Or download selected files via curl:
curl --proto '=https' --tlsv1.2 -fsSLO \
  https://github.com/fike/monangar/releases/download/v0.3.0/SHA256SUMS.txt \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/SHA256SUMS.txt.sigstore.json \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-uefi-signing.crt \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-pcr-policy.json \
  -O https://github.com/fike/monangar/releases/download/v0.3.0/monangar-v0.3.0-installer-x86_64.iso

# 1. Verify keyless Sigstore Cosign signature over SHA256SUMS.txt:
cosign verify-blob \
  --bundle SHA256SUMS.txt.sigstore.json \
  --certificate-identity "https://github.com/fike/monangar/.github/workflows/release.yml@refs/tags/v0.3.0" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  SHA256SUMS.txt

# 2. Verify SHA-256 checksums (use --ignore-missing when verifying a partial curl subset):
sha256sum -c SHA256SUMS.txt
# sha256sum -c --ignore-missing SHA256SUMS.txt

# 3. Verify SLSA Build Provenance attestations on published assets:
gh attestation verify monangar-v0.3.0-uefi-signing.crt --repo fike/monangar
gh attestation verify monangar-v0.3.0-pcr-policy.json --repo fike/monangar
gh attestation verify monangar-v0.3.0-installer-x86_64.iso --repo fike/monangar

# 4. Verify UEFI PE Authenticode UKIs, dm-verity rootfs, and inspect PCR policy:
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-installer-x86_64.efi
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-slot-a.efi
sbverify --cert monangar-v0.3.0-uefi-signing.crt monangar-v0.3.0-slot-b.efi

ROOT_HASH="$(awk -F= '/^ROOT_HASH=/{print $2; exit}' monangar-v0.3.0-rootfs.verity.env)"
veritysetup verify monangar-v0.3.0-rootfs.erofs monangar-v0.3.0-rootfs.verity "${ROOT_HASH}"

python3 -m json.tool monangar-v0.3.0-pcr-policy.json
```

### Install/Boot Summary & `v0.3.0` Caveats

- **Secure Boot `db` enrollment (`monangar-v0.3.0-uefi-signing.crt`):** Convert PEM to DER (`openssl x509 -in monangar-v0.3.0-uefi-signing.crt -outform DER -out uefi-signing.der`) and enroll it into UEFI `db` in firmware Setup or OVMF Device Manager / `virt-fw-vars`. (`../scripts/enroll-ovmf-vars.sh` generates local test keys for KVM E2Es and does not enroll `monangar-v0.3.0-uefi-signing.crt`.)
- **Unattended ISO (`monangar-v0.3.0-installer-x86_64.iso`):** Write to USB via `sudo dd if=monangar-v0.3.0-installer-x86_64.iso of=/dev/sdX bs=4M status=progress conv=fsync`. **Destructive auto-wipe warning:** `ibitus-install` has no confirmation prompt and automatically wipes and partitions the first non-removable disk `>= 5 GiB` (`nvme*` > `vd*` > `sd*`); detach any disks with data you want to keep before booting.
- **iPXE PXE boot (`monangar-v0.3.0-installer-x86_64.ipxe` + `.efi`):** Host both files on HTTP/HTTPS; override `${base-url}` in DHCP/iPXE if not serving from the default `https://boot.ibitus.internal/v0.3.0`.
- **Raw disk image (`monangar-v0.3.0-disk-x86_64.img.zst`):** Decompress with `zstd -d monangar-v0.3.0-disk-x86_64.img.zst -o ibitus-disk.img`. Note that `disk-x86_64.img.zst` ships with `--prod-profile` (`--require-luks2 --require-watchdog`) and an unformatted `state` partition (partition 6) without `state-luks.sealed`.
- **Generic release `system-cotes.toml` & builder/test caveats:**
  - The generic release `system-cotes.toml` configures steady-state mTLS without `--allow-maintenance-mode` or `day0-seed.json`; use `build-installer-media.sh --day0-seed` (or `--allow-maintenance-mode`) when deploying Day-0 Maintenance Mode or custom PKI.
  - `build-sysext.sh` and `build-uki-disk.sh` default `--os-version` to `0.2.0` (pass `--os-version 0.3.0`); `build-sysext.sh` requires Python `3.14+` (`compression.zstd`).
  - Live QEMU/KVM E2E scripts require `x86_64` `/dev/kvm`; `run-prod-profile-e2e.sh` defaults `IBITUS_PROD_MAX_BOOT_SECS=10.0` (`20.0` in nested-KVM CI), and QEMU `hostfwd` polling causes a 5 s staircase jump in `run-poc1-functional.sh` / `run-dogfood-e2e.sh` when guest startup crosses `5.0 s`.
- **Full end-to-end guides (`ibitus-os`):** See [`download-verify-and-install.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/download-verify-and-install.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/download-verify-and-install.html)), [`day2-node-operations.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/day2-node-operations.md) ([HTML](https://fike.github.io/ibitus-os/docs/how-to/day2-node-operations.html)), and [`known-issues-and-limitations.md`](https://github.com/fike/ibitus-os/blob/main/docs/reference/known-issues-and-limitations.md) ([HTML](https://fike.github.io/ibitus-os/docs/reference/known-issues-and-limitations.html)).

## Operator & Release Engineer Guide ("Who Will Use It")

- **Who uses Monangar:** Node operators, release engineers, and CI runners building reproducible IbitusOS `v0.3.0` bootable disk images, unattended bare-metal NVMe installers (`efi`/`iso`/`ipxe`), signed `sysext` extensions, or validating QEMU/KVM PoC gates.
- **Execution environments:**
  - **Containerized builder (`../toolchain/Dockerfile`):** Rootless (`USER ibitus`) Ubuntu 26.04 builder with `ukify`, `sbsign`, `mkfs.erofs`, `veritysetup`, `musl-gcc`, `swtpm`, and Python 3.14 (`compression.zstd`). Inspect host tool gaps with `./toolchain/check-host-deps.sh`.
  - **Online vs. offline boundary:** Only `build-kernel.sh` (PGP + `kernel/linux-6.12.sha256`), `build-ntpd-rs.sh` (`image/ntpd-rs.sha256`), and `package-release.sh` (without `--offline`, for `uirapia advisories sync .`) access the network. All image packing, signing, installer, and KVM scripts run offline once inputs are cached in `cache/`.
  - **Important `--os-version` defaults:**
    - `scripts/build-sysext.sh` defaults `--os-version` to `0.2.0` in code; operators building extensions for **`v0.3.0` nodes MUST pass `--os-version 0.3.0`**.
    - `scripts/build-uki-disk.sh` defaults `--os-version` to `0.2.0` in code; pass `--os-version 0.3.0` when invoking it directly for `v0.3.0` images (`scripts/build-release-images.sh --tag v0.3.0` sets `--os-version 0.3.0` automatically).
- **Institutional release keys (`--require-release-keys`):** Production releases forbid `PkKek-1-snakeoil.*` and ephemeral keys. See [`key-management-rotation-and-loss.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/key-management-rotation-and-loss.md) for creating, backing up, rotating, and uploading `IBITUS_UEFI_KEY_PEM`, `IBITUS_UEFI_CERT_PEM`, and `IBITUS_PCR_POLICY_KEY_DER_B64`.

## Operational Checklists ("What Needs to Be Done")

### Checklist A: Build & Verify `v0.3.0` Production Release Images Locally

1. [ ] Ensure sibling `../ibitus-os` is checked out at `v0.3.0` (or set `IBITUS_OS_DIR=/path/to/ibitus-os`) and run `./toolchain/check-host-deps.sh` (or use `toolchain/Dockerfile`).
2. [ ] Generate or provision institutional non-snakeoil UEFI `db` keypair (`IBITUS_UEFI_KEY`, `IBITUS_UEFI_CERT`) and ECDSA P-256 PKCS#8 DER PCR policy key (`IBITUS_PCR_POLICY_KEY_DER`) per [`key-management-rotation-and-loss.md`](https://github.com/fike/ibitus-os/blob/main/docs/how-to/key-management-rotation-and-loss.md).
3. [ ] Populate `cache/` (online once) or reuse cached `vmlinuz-6.12.121-ibitus` and `ntpd-rs v1.9.0` binaries via `./scripts/build-kernel.sh` and `./scripts/build-ntpd-rs.sh --cache-dir cache`.
4. [ ] Build and verify the **11 reproducible image assets** into `out/release-v0.3.0` (add `--offline` if `cache/` and Cargo dependencies are pre-populated):
   ```bash
   ./scripts/build-release-images.sh \
     --tag v0.3.0 \
     --out out/release-v0.3.0 \
     --uefi-key /path/to/uefi.key \
     --uefi-cert /path/to/uefi.crt \
     --pcr-policy-key /path/to/pcr-policy.pk8.der \
     --require-release-keys
   ```
5. [ ] Or build the full **13 release assets** (`monangar-v0.3.0-factory.tar.gz`, `monangar-v0.3.0.cdx.json`, plus all 11 image assets) and `SHA256SUMS.txt` via:
   ```bash
   ./scripts/package-release.sh --tag v0.3.0 --out dist --require-release-keys
   ```

### Checklist B: Build & Verify a Signed `v0.3.0` `sysext` Extension

1. [ ] Verify Python `3.14+` (`compression.zstd`) is on `PATH` (or inside `toolchain/Dockerfile`).
2. [ ] Stage an immutable, zero-shell extension directory (no SUID/SGID, no writable bits, no broken symlinks, no private key material).
3. [ ] Explicitly pass **`--os-version 0.3.0`** (overriding the script's `0.2.0` default) and pass `--kernel-cert` if any `.ko` / `.ko.zst` modules are included:
   ```bash
   ./scripts/build-sysext.sh \
     --name my-ext \
     --version 0.3.0 \
     --os-version 0.3.0 \
     --src-dir /path/to/staged-ext \
     --signing-key /path/to/sysext-ed25519.key \
     --key-id ibitus-sysext-1 \
     --out-dir out/sysext
   ```
4. [ ] Distribute the 7 deterministic outputs (`my-ext.{erofs,verity,roothash,verity.env,sig,raw.sig,manifest.json}`) and verify mounting via `ibctl pisasu sysext mount`.

### Checklist C: Run Pre-PR & Live KVM Verification

1. [ ] Run fast offline verification on every change: `./scripts/verify.sh --strict`.
2. [ ] Run pre-release parity & supply-chain checks: `./scripts/release-check.sh --tag v0.3.0` (pass `--skip-verify` if `verify.sh --strict` just succeeded).
3. [ ] On a KVM host with `/dev/kvm`, OVMF, and `swtpm`, run the 10 E2E scripts (or the core 6-suite CI subset in `.github/workflows/kvm-e2e.yml`) and `./scripts/run-poc1-soak.sh --profile accelerated`.

## Script Inventory

| Script | Key Flags & Defaults | Purpose |
| :--- | :--- | :--- |
| [`../scripts/build-kernel.sh`](../scripts/build-kernel.sh) | `--dry-run`, `--force`, `--profile monolithic\|signed-modules` (default `monolithic`), `--out PATH` (default `cache/vmlinuz-6.12.121-ibitus`) | Verifies Linux `6.12.121` PGP (`kernel/keys/kernel-org-autosigner.gpg`) + SHA-256 (`kernel/linux-6.12.sha256`), merges `kernel/linux-6.12-kspp.config` (plus `linux-6.12-kspp-signed-modules.config` with `IBITUS_MODULE_SIGNING_KEY` when `signed-modules`), enforces KSPP Kconfig invariants, and builds `bzImage` (**online** download) |
| [`../scripts/build-ntpd-rs.sh`](../scripts/build-ntpd-rs.sh) | `--dry-run`, `--force`, `--cache-dir DIR` (default `cache`), `--out-dir DIR` (default `out/ntpd-rs`) | Verifies pinned `ntpd-rs` `v1.9.0` SHA-256 (`image/ntpd-rs.sha256`) and cross-compiles static-pie `musl` `ntp-daemon` and `ntp-ctl` (NTS enabled; **online** download) |
| [`../scripts/build-storage-utils.sh`](../scripts/build-storage-utils.sh) | `--dry-run`, `--out-dir DIR` (default `out/storage-utils`) | Compiles all 5 static-PIE `musl` C11 storage utilities from `tools/storage-utils/` (`losetup`, `veritysetup`, `blkdiscard`, `ibitus-dm-crypt`, `ibitus-partprobe`) (**offline**) |
| [`../scripts/build-erofs-verity.sh`](../scripts/build-erofs-verity.sh) | `--dry-run`, `--audit-only`, `--allow-minimal-rootfs`, `--rootfs-dir DIR`, `--out-dir DIR` (default `out`) | Rejects missing `system_cotes` parity, SUID/SGID, forbidden paths, file capabilities, broken symlinks, or shells; builds deterministic `zstd` EROFS + SHA-256 `dm-verity` hash tree and emits `ibitus-rootfs.{erofs,verity,roothash,verity.env}` (**offline**) |
| [`../scripts/build-sysext.sh`](../scripts/build-sysext.sh) | `--dry-run`, `--name`, `--version`, `--src-dir`, `--signing-key`, `--key-id` (default `ibitus-sysext-1`), `--out-dir` (default `out/sysext`), `--os-version` (**defaults to `0.2.0`** — pass `0.3.0` for `v0.3.0`), `--kernel-cert` (mandatory if any `.ko*`), `--source-date-epoch` (default `1765641600`) | Requires **Python 3.14** (`compression.zstd`). Runs pre-pack security audit and emits 7 deterministic files: `<name>.{erofs,verity,roothash,verity.env,sig,raw.sig,manifest.json}` (**offline**) |
| [`../scripts/build-uki-disk.sh`](../scripts/build-uki-disk.sh) | `--dry-run`, `--format-state`, `--state-seed-dir DIR`, `--luks-keyfile PATH`, `--day0-seed PATH`, `--pcr-policy PATH`, `--slot-b-tries N` (default `0`), `--prod-profile`, `--os-version X.Y.Z` (**defaults to `0.2.0`** — pass `0.3.0` for `v0.3.0`), `--disk-uuid-seed STR`, `--kernel`, `--erofs`, `--verity`, `--verity-env`, `--uefi-key`, `--uefi-cert`, `--out-dir DIR` (default `out`), `--extra-cmdline STR`, `--source-date-epoch SECS` | Assembles signed `systemd-boot` + Slot A/B UKIs embedding `PARTUUID` `dm-mod.create="verity-root,..."` (`restart_on_corruption`) and packs `ESP`, `root-{a,b}`, `verity-{a,b}`, and optional `ext4` or LUKS2 state into an 8 GiB A/B GPT image (**offline**) |
| [`../scripts/enroll-ovmf-vars.sh`](../scripts/enroll-ovmf-vars.sh) | `--dry-run`, `--out-dir DIR`, `--vars-template PATH` (default `/usr/share/OVMF/OVMF_VARS_4M.fd`) | Generates fresh RSA-2048 PK/KEK/db Secure Boot keys (zero snakeoil) and writes `OVMF_VARS_4M.custom.fd` (**offline**) |
| [`../scripts/build-installer-media.sh`](../scripts/build-installer-media.sh) | `--dry-run`, `--kernel`, `--installer-bin`, `--partprobe-bin`, `--erofs`, `--verity`, `--verity-env`, `--state-ext4`, `--pcr-policy`, `--slot-a-uki`, `--slot-b-uki`, `--uefi-key`, `--uefi-cert`, `--day0-seed`, `--luks-iterations N` (default `100000`), `--extra-cmdline`, `--os-version` (default `0.3.0`), `--efi-name` (default `ibitus-installer.efi`), `--out-dir DIR` (default `out/installer`), `--source-date-epoch SECS` | Builds deterministic `ibitus-installer.iso` (pure Python ECMA-119 + El Torito EFI), signed installer UKI, `ibitus-installer.ipxe`, and `SHA256SUMS` (**offline**) |
| [`../scripts/build-release-images.sh`](../scripts/build-release-images.sh) | `--tag <vX.Y.Z>`, `--out <DIR>`, `--ibitus-os-dir <DIR>`, `--uefi-key`, `--uefi-cert`, `--pcr-policy-key`, `--source-date-epoch`, `--require-uefi-key`, `--require-release-keys`, `--offline`, `--dry-run` | Stages strict production 7-Cotis rootfs (zero dev escape hatches, zero snakeoil, zero `ibitus-cotis-probe`), validates zero test Cargo features, builds deterministic EROFS/`dm-verity`, Pass 1/Pass 2 signed Slot A/B UKIs, RFC 6979 `pcr-policy.json`, `disk-x86_64.img.zst`, and installer UKI/ISO/iPXE media (**11 verified image assets**) |
| [`../scripts/package-release.sh`](../scripts/package-release.sh) | `--tag <vX.Y.Z>`, `--out <DIR>` (default `dist`), `--verify`, `--offline`, `--factory-only`, `--require-release-keys`, `--sign-local`, `--publish`, `--dry-run` | Packages deterministic `monangar-${TAG}-factory.tar.gz`, 11 OS image/UKI/ISO/policy/cert assets (unless `--factory-only`), and `monangar-${TAG}.cdx.json` CycloneDX 1.6 SBOM/VEX (**13 total `monangar-*` release assets** + `SHA256SUMS.txt`). Plane 1: keyed `COSIGN_KEY` + `cosign verify-blob --key`. Plane 2 (`.github/workflows/release.yml`): keyless Fulcio/OIDC + SLSA Build Provenance |
| [`../scripts/run-qemu-poc1.sh`](../scripts/run-qemu-poc1.sh) | `--dry-run`, `--disk PATH`, `--host-port PORT` (default `17443`), `--tpm-state DIR`, `--ovmf-code`, `--ovmf-vars-template`, `--smbios-seed PATH`, `--watchdog`, `--allow-reboot`, `--reset-vars` | Launches `swtpm` TPM 2.0 CRB + QEMU/KVM (`q35,smm=on,accel=kvm`) with writable per-run `OVMF_VARS.fd`, `virtio-rng-pci`, and user-mode port forwarding (**offline**) |
| [`../scripts/run-poc1-functional.sh`](../scripts/run-poc1-functional.sh) | `--dry-run`, `--host-port PORT` (default `17443`), `--timeout SECS` (default `30`) | End-to-end PoC-1 test: builds kernel + static `musl` `ipisd`/`oquenad` + host `ibctl`, boots VM, asserts `boot < 10 s`, `ipisd_rss < 8 MiB`, `dm_verity_enforced`, `tpm_ready`, `tecus` saga commit, and Cedar default-deny |
| [`../scripts/run-dogfood-e2e.sh`](../scripts/run-dogfood-e2e.sh) | `--dry-run`, `--host-port PORT` (default `18443`), `--timeout SECS` (default `40`) | Full 7-System-Cotis Dogfood E2E test with `--format-state` `ext4` on `/dev/vda6`, TPM/Factotum, Netlink, Tier 1 `ibitus-cotis-probe`, inspect bundle, and live `ibctl node reboot` cross-reboot state check |
| [`../scripts/run-v020-substrate-e2e.sh`](../scripts/run-v020-substrate-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19443`), `--timeout SECS` (default `60`) | Substrate regression test: static `musl` `ntpd-rs`, Day-0 seed, SMBIOS OEM, `i6300esb` watchdog, live `systemd-boot` 3-fail Slot B → Slot A rollback, and rootless LUKS2 state header verification |
| [`../scripts/run-luks2-e2e.sh`](../scripts/run-luks2-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19543`), `--timeout SECS` (default `60`) | Live LUKS2 TPM 2.0 `IBTPMv3` PCR-bound (`[7,11,12]`) unseal, deferred watchdog ordering (`luks2 < watchdog < started N System Cotes`), cross-reboot persistence, and delegated PID 1 `ResetNode` wipe |
| [`../scripts/run-maintenance-e2e.sh`](../scripts/run-maintenance-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19643`), `--timeout SECS` (default `60`) | Verifies Day-0 Maintenance Mode ephemeral PQ-TLS 1.3 attested by TPM-EK fingerprint, wrong-pin rejection, `ibctl apply` provisioning, and reboot persistence |
| [`../scripts/run-installer-e2e.sh`](../scripts/run-installer-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19743`), `--timeout SECS` (default `90`) | Boots `ibitus-installer.iso` against a blank 8 GiB virtual NVMe disk, verifies GPT A/B + LUKS2 + ESP offline, detaches ISO, and boots the installed NVMe disk standalone |
| [`../scripts/run-prod-profile-e2e.sh`](../scripts/run-prod-profile-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19843`), `--timeout SECS` (default `90`) | Strict production-profile E2E with custom non-snakeoil PK/KEK/db Secure Boot, live RFC 8915 NTS sync, `IBTPMv3` LUKS2, deferred watchdog ordering, `ibctl doctor --profile prod` `7/7 PASS (0 WAIVED)`, and negative untrusted-UKI check (`IBITUS_PROD_MAX_BOOT_SECS` default `10.0`, CI `20.0`) |
| [`../scripts/run-ab-dr-e2e.sh`](../scripts/run-ab-dr-e2e.sh) | `--dry-run`, `--host-port PORT` (default `19943`), `--timeout SECS` (default `90`) | Live `v0.2.0 <-> v0.3.0` A/B upgrade over `IBTPMv3` LUKS2, 3-fail UEFI `dm-verity` rollback (`< 30 s`), and offline `IBESC1\0` LUKS2 disaster-recovery unwrap/decrypt |
| [`../scripts/run-sysext-e2e.sh`](../scripts/run-sysext-e2e.sh) | `--dry-run`, `--skip-qemu`, `--require-qemu`, `--timeout SECS` (default `30`) | Negative pre-pack audit rejections, build reproducibility, signed `.ko`/`.ko.zst` CMS check, and QEMU/KVM + OVMF Secure Boot + `swtpm` read-only EROFS + `dm-verity` `sysext` E2E verification |
| [`../scripts/run-kernel-caps-e2e.sh`](../scripts/run-kernel-caps-e2e.sh) | `--dry-run`, `--timeout SECS` (default `30`), `--kernel PATH` | Boots Linux `6.12.121` under QEMU/KVM + OVMF Secure Boot + `swtpm` with virtual NVMe and VirtIO-SCSI disks, asserting BTF, `bpffs`, `overlay`, `NETLINK_ROUTE` (`veth`/bond/VLAN/bridge/VRF), `XFS`, PSI, cgroup v2, lockdown `[integrity]`, `io_uring_disabled=2`, zero shell, and Landlock ABI |
| [`../scripts/run-poc1-soak.sh`](../scripts/run-poc1-soak.sh) | `--dry-run`, `--profile smoke\|accelerated\|timed-watcher\|full-24h` (default `accelerated`), `--report-json PATH` | Runs `poc1-gate.toml` soaks (`100k` RPCs, `1k` `SIGKILL` restarts, `17,280` TLS rotations, or `12×5 s` watcher probes; literal `full-24h` burn-in deferred to `v0.4.0`) |
| [`../scripts/test-storage-utils.sh`](../scripts/test-storage-utils.sh) | `--strict` | Negative and boundary tests for the C11 storage utilities (overflow, DM injection, symlinks, `parse_u64`) |
| [`../scripts/test-rootfs-audit.sh`](../scripts/test-rootfs-audit.sh) | *(always fast)* | Positive and negative tests for `build-erofs-verity.sh` pre-pack binary parity, key-leak, FIFO, and symlink guards |
| [`../scripts/test-common-and-repro.sh`](../scripts/test-common-and-repro.sh) | *(always fast)* | Unit tests for `scripts/lib/common.sh`, RFC 6979 ECDSA determinism, `enroll-ovmf-vars.sh`, and 2-build bit-for-bit UKI/GPT/`ext4` reproducibility |
| [`../scripts/verify.sh`](../scripts/verify.sh) | `--strict`, `--skip-uirapia` | Unified pre-PR verification gate (SPDX, `bash -n`, `shellcheck`, harness parity, `verify-manifest.sh`, unit tests, all `--dry-run` checks, `uirapia scan`) |
| [`../scripts/release-check.sh`](../scripts/release-check.sh) | `--tag vX.Y.Z`, `--allow-dirty`, `--skip-verify` / `--reuse-results` | Pre-release gate: runs `verify.sh --strict` (unless `--skip-verify`), OpenSSF file/workflow SHA/DCO/Markdown link/SemVer parity checks, and Uirapia SARIF 2.1.0 + CycloneDX 1.6 SBOM + OpenVEX v0.2.0 checks |
| [`../scripts/run-scorecard.sh`](../scripts/run-scorecard.sh) | `--compare-api`, `--strict-api`, `--repo`, `--repo-mode`, `--local-only`, `--offline`, `--dry-run` | Runs local OpenSSF Scorecard checks (native `scorecard` or pinned container digest) and compares against published API scores |
| [`../scripts/upload-sarif.sh`](../scripts/upload-sarif.sh) | `--sarif PATH`, `--repo owner/repo`, `--ref GIT_REF`, `--commit SHA`, `--optional`, `--dry-run` | Uploads gzip+base64 Uirapia SARIF 2.1.0 results directly to GitHub Code Scanning via REST API on Sumex `post_merge` runs |
| [`../image/verify-manifest.sh`](../image/verify-manifest.sh) | *(always fast)* | Enforces kernel Kconfig, `.cmdline`, A/B partition labels, and forbidden binary invariants |

## Developer & Contributor Workflow ("Who Will Develop / Maintain It")

- **Script safety invariants:** All shell scripts use `set -euo pipefail`, keep `SPDX-License-Identifier: Apache-2.0` in the header, validate paths with `scripts/lib/common.sh` (`ibitus_validate_safe_dir`, `ibitus_reject_symlink_path`), and support `--dry-run` so CI runners without KVM/QEMU/mkfs tools can validate arguments and pipelines.
- **Required pre-commit gates:** Run `./scripts/verify.sh --strict` and `./scripts/release-check.sh --tag v0.3.0 --skip-verify`, then commit locally with DCO sign-off and SSH signature (`git commit -s -S`). Never commit private keys or generated `.png` files.

## Benchmark & Acceptance Criteria

PoC-1 Boot & RPC thresholds plus the **7-System-Cotis** Dogfood flow, strict `--profile prod` (`7/7 doctor`), `IBTPMv3` LUKS2 + `IBESC1\0` DR, Day-0 Maintenance Mode, unattended NVMe installer, and `v0.2.0 <-> v0.3.0` A/B rollback are verified with **10/10 live QEMU/KVM E2E suites passing** in `v0.3.0`. Remaining hardware/VMM/eBPF PoC-2..5 gates below define planned `v0.4.0+` criteria:

- [Benchmark Methodology & Protocol](../benchmarks/README.md)
- [PoC-1 Machine-Readable Gate Thresholds](../benchmarks/poc1-gate.toml)
