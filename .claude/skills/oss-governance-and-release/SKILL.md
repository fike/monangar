---
name: oss-governance-and-release
description: "Audits monangar OpenSSF/Apache-2.0 posture, DCO trailers, zero-keys manifest checks, GitHub launch hardening, and verifiable SLSA releases."
license: Apache-2.0
---

# Open-Source Governance & Verifiable Release Workflow (`monangar`)

<!-- SPDX-License-Identifier: Apache-2.0 -->

## Steps

1. **Pre-Publish OpenSSF & Zero-Keys Audit:**
   - Verify `LICENSE`, `NOTICE`, `SECURITY.md`, `GOVERNANCE.md`, `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, `.github/CODEOWNERS`, and `uirapia.toml`.
   - Confirm no UKI/TUF private keys exist anywhere in the tree, verify DCO `Signed-off-by` trailers, and pass the unified pre-PR gate:
     ```bash
     ./scripts/verify.sh --strict
     ```

2. **Public Repository Launch & GitHub Hardening (`quatiara` -> `ibitus-os` -> `monangar` -> `boasaba`):**
   - Dry-run and launch via sibling `../ibitus-os/scripts/bootstrap-github-repos.sh --dry-run` (then `--execute`), ensuring `main` enforces `./scripts/verify.sh --strict` (Sumex primary check) and `Verify DCO Signed-off-by`, Private Vulnerability Reporting, Dependabot alerts/updates, and Secret Scanning + Push Protection.

3. **Cut a Verifiable Release (`vX.Y.Z`):**
   - Update `CHANGELOG.md`, keep `SOURCE_DATE_EPOCH` deterministic in packaged build specs, run `./scripts/release-check.sh --tag vX.Y.Z` (requires `uirapia >= 0.3.0`; validates SARIF 2.1.0 via `uirapia scan . --git-history=auto --format sarif`, `uirapia advisories status`, CycloneDX 1.6 SBOM, and OpenVEX v0.2.0), push tag `vX.Y.Z`, and verify `.github/workflows/release.yml` emits the factory tarball, `monangar-vX.Y.Z.cdx.json` SBOM, `SHA256SUMS.txt`, SLSA Build Provenance, and `SHA256SUMS.txt.sigstore.json`.
