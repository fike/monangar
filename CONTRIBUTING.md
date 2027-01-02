# Contributing to Monangar

<!-- SPDX-License-Identifier: Apache-2.0 -->

Monangar follows an **Issue-First**, **Verification-First** workflow.

## Workflow

1. Link an open GitHub Issue before modifying kernel fragments, partition layouts, build scripts, C11 storage utilities, or benchmark gates.
2. Author atomic, bisectable commits using [Conventional Commits](https://www.conventionalcommits.org/) with DCO sign-off and an SSH commit signature (`git commit -s -S`).
3. Keep all build scripts POSIX/Bash safe (`set -euo pipefail`), validate user paths via `scripts/lib/common.sh` (`ibitus_validate_safe_dir`, `ibitus_reject_symlink_path`), declare `# SPDX-License-Identifier: Apache-2.0` within the first 6 lines of every script/C/YAML file, and support `--dry-run` where QEMU/KVM/mkfs tools may be absent in lightweight CI runners.
4. Never commit private keys, snakeoil signing material, or generated binary `.png` artifacts.

## Contributor Pre-Commit Checklist

1. [ ] **Verify host / container toolchain:** Run `./toolchain/check-host-deps.sh` (or build inside `toolchain/Dockerfile` as non-root `USER ibitus`).
2. [ ] **Run unified strict verification:** `./scripts/verify.sh --strict` (SPDX headers, `bash -n`, `shellcheck`, multi-agent harness parity, `image/verify-manifest.sh`, `test-rootfs-audit.sh`, `test-common-and-repro.sh`, `test-storage-utils.sh --strict`, all `--dry-run` script checks, and `uirapia scan . --git-history=auto`).
3. [ ] **Run pre-release parity gate:** `./scripts/release-check.sh --tag v0.3.0 --skip-verify` (or omit `--skip-verify` to run `verify.sh --strict` inline).
4. [ ] **Run KVM E2Es when touching boot/kernel/storage/sysext scripts:** Execute affected `./scripts/run-*-e2e.sh` suites with sibling `../ibitus-os` and `/dev/kvm`.
5. [ ] **Commit with DCO + SSH signature:** `git commit -s -S -m "<type>(<scope>): <summary>"` (use `git tag -s` for release tags; never push unreviewed release tags or use `--admin`).

## Mandatory Local Verification (`.sumex/pipeline.ts`)

```bash
# Pre-PR unified gate (SPDX headers, bash -n, shellcheck, harness parity, manifest, unit tests, dry-runs, uirapia):
./scripts/verify.sh --strict

# Pre-release parity gate (adds workflow SHA/injection audit, DCO history, link audit, SemVer parity, SARIF 2.1.0, CycloneDX 1.6 SBOM & OpenVEX):
./scripts/release-check.sh --tag v0.3.0

# Optional host binary availability report:
./toolchain/check-host-deps.sh
```

## Multi-Agent Harness

Edit `AGENTS.md`, `kernel/AGENTS.md`, or `.agents/` and run `./scripts/sync-agents.sh` to regenerate `CLAUDE.md`, `GEMINI.md`, `.claude/`, `.cursor/`, `.vscode/mcp.json`, `.mcp.json`, and `.github/{agents,copilot-instructions.md}` (validated by `./scripts/test-sync-agents.sh`).
