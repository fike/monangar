---
name: verify-and-release-gates
description: "Runs Monangar pre-PR quality gates matching .sumex/pipeline.ts (bash -n, shellcheck, verify-manifest, dry-runs, sync-agents, and uirapia SAST)."
license: Apache-2.0
---

# Verify Monangar Quality Gates

Run the unified deterministic scripts matching `.sumex/pipeline.ts` (`pre_pr` -> `release`) and `.github/workflows/*.yml`:

1. **Unified Pre-PR Gate (SPDX headers, `bash -n`, `shellcheck`, harness parity, `./image/verify-manifest.sh`, all script `--dry-run` passes, and `uirapia scan --git-history=auto`):**
   ```bash
   ./scripts/verify.sh --strict
   ```
2. **Pre-Release Parity Gate (`verify.sh --strict` + OpenSSF files, workflow SHA/injection audit, DCO history, Markdown link audit, SARIF 2.1.0, `advisories status`, CycloneDX 1.6 SBOM, and OpenVEX v0.2.0 verification):**
   ```bash
   ./scripts/release-check.sh --tag vX.Y.Z
   ```
3. **Optional Host Tooling Check:**
   ```bash
   ./toolchain/check-host-deps.sh
   ```
