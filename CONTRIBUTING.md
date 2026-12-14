# Contributing to Monangar

<!-- SPDX-License-Identifier: Apache-2.0 -->

Monangar follows an **Issue-First**, **Verification-First** workflow.

## Workflow

1. Link an open GitHub Issue before modifying kernel fragments, partition layouts, build scripts, or benchmark gates.
2. Author atomic, bisectable commits using [Conventional Commits](https://www.conventionalcommits.org/) with DCO sign-off (`git commit -s`).
3. Keep all build scripts POSIX/Bash safe (`set -euo pipefail`) and runnable in `--dry-run` mode where QEMU/KVM/mkfs tools may be absent in lightweight CI runners.

## Mandatory Local Verification (`.sumex/pipeline.ts`)

```bash
# Pre-PR unified gate (SPDX headers, bash -n, shellcheck, harness parity, manifest, dry-runs, uirapia):
./scripts/verify.sh --strict

# Pre-release parity gate (adds workflow SHA/injection audit, DCO history, link audit, and SARIF 2.1.0):
./scripts/release-check.sh --tag v0.1.0

# Optional host binary availability report:
./toolchain/check-host-deps.sh
```

## Multi-Agent Harness

Edit `AGENTS.md`, `kernel/AGENTS.md`, or `.agents/` and run `./scripts/sync-agents.sh` to regenerate `CLAUDE.md`, `GEMINI.md`, `.claude/`, `.cursor/`, `.vscode/mcp.json`, `.mcp.json`, and `.github/{agents,copilot-instructions.md}`.
