# Project Governance (`GOVERNANCE.md`)

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** (from Old Tupi *monhangara*, meaning "maker / builder") produces reproducible, cryptographically verified Unified Kernel Image (UKI) + EROFS + `dm-verity` A/B artifacts and executes the empirical PoC and benchmark harness for **IbitusOS**. It is governed in alignment with **The Apache Way** and **OpenSSF Best Practices**.

## 1. Mission & Non-Negotiable Principles

1. **Apache-2.0 Open Source:** All build scripts, kernel Kconfig fragments, image manifests, containerfiles, and benchmark harnesses are licensed under the [Apache License, Version 2.0](./LICENSE).
2. **Bit-for-Bit Reproducibility:** Rootfs EROFS and `dm-verity` builds pin `SOURCE_DATE_EPOCH`, root ownership (`--all-root`), and deterministic filesystem UUIDs.
3. **Zero Desktop & Zero Shell Attack Surface:** Kernel configs prohibit DRM/sound/Bluetooth/WLAN subsystems, and rootfs manifests strictly reject SUID/SGID bits, `/bin/sh`, `sshd`, and `sudo`.
4. **Methodological Benchmark Rigor:** All published PoC numbers separate cold-start, snapshot restore, and steady-state phases and report full tail percentiles (`p50`, `p95`, `p99`, `p99.9`, `max`).

## 2. Governance & Accountability

- **Lead Maintainer (`@fike`):** Holds final approval on kernel profiles, rootfs manifests, signing workflows, and releases.
- **DCO Sign-Off:** All commits must include `Signed-off-by` (`git commit -s`).
- **Mandatory Gates:** `bash -n` / `shellcheck`, `./image/verify-manifest.sh`, dry-run pipeline verification, and `uirapia scan .`.
