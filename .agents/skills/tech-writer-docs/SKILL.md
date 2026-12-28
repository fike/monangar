---
name: tech-writer-docs
description: "Reviews and updates monangar README.md and docs/README.md, checking script flags, KSPP/UKI configs, PoC metrics, and cross-links to ibitus-os docs."
license: Apache-2.0
---

# `monangar` Technical Writing & Reproducibility Sync

<!-- SPDX-License-Identifier: Apache-2.0 -->

## Workflow

1. **Inspect Build Ground Truth First:**
   - Read the authoritative specs and scripts before editing prose or command examples:
     - `kernel/linux-6.12-kspp.config`, `kernel/linux-6.12-kspp-signed-modules.config`, and `kernel/cmdline.txt`
     - `image/partitions-ab.sfdisk` and `image/rootfs-manifest.toml`
     - `benchmarks/poc1-gate.toml` and `toolchain/check-host-deps.sh`
     - `scripts/{build-kernel,build-ntpd-rs,build-erofs-verity,build-sysext,build-uki-disk,run-qemu-poc1,run-poc1-functional,run-dogfood-e2e,run-sysext-e2e,run-v020-substrate-e2e}.sh`

2. **Verify Runnable Commands & Measured Results:**
   - Every shell snippet in `README.md` or `docs/README.md` must match real script flags and deterministic `SOURCE_DATE_EPOCH` defaults.
   - Distinguish **Verified** QEMU/KVM results (`5.723 s` / `1.28 MiB` `ipisd` RSS PoC-1; `5.475 s` / `1.39 MiB` `ipisd` RSS 6-Cotis Dogfood E2E; Linux `6.12.121`) from remaining **Planned / In Progress** PoC-1..5 gates.

3. **Keep Cross-Repo Links Synchronized:**
   - Ensure `README.md` and `docs/README.md` accurately link to `https://github.com/fike/ibitus-os/blob/main/docs/how-to/reproducible-uki-erofs-images.md` and `https://github.com/fike/ibitus-os/blob/main/docs/reference/poc-gates-and-status.md`.

4. **Verify Before Finishing:**
   ```bash
   ./scripts/test-sync-agents.sh
   bash -n image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
   shellcheck image/verify-manifest.sh toolchain/check-host-deps.sh scripts/*.sh
   ./image/verify-manifest.sh
   uirapia scan .
   ```
