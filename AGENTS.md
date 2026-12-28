# Agent Guidelines (`monangar`)

<!-- SPDX-License-Identifier: Apache-2.0 -->

`monangar` builds immutable OS artifacts and runs PoC/benchmark gates for IbitusOS.

## Non-Negotiable Rules

1. **Zero Desktop & Zero Shell:** Never enable `CONFIG_DRM`, `CONFIG_SOUND`, `CONFIG_BT`, or `CONFIG_WLAN` in `kernel/`, and never allow `/bin/sh`, `sshd`, `sudo`, or SUID/SGID binaries in `image/rootfs-manifest.toml`.
2. **Determinism Required:** Every filesystem or image generation step must honor `SOURCE_DATE_EPOCH` and deterministic UUID/root ownership flags.
3. **Never Commit Real Signing Keys:** UKI/Secure Boot/TUF private keys must never enter git.
4. **Multi-Agent Harness (`AGENTS.md`, `kernel/AGENTS.md`, `.agents/`):** Never hand-edit generated files (`CLAUDE.md`, `GEMINI.md`, `.claude/`, `.cursor/`, `.github/agents/`, `.github/copilot-instructions.md`, `.mcp.json`, `.vscode/mcp.json`). Run `./scripts/sync-agents.sh` after editing source files.
5. **Documentation Discipline (`README.md`, `docs/`):** Keep `README.md` and `docs/README.md` synchronized with `kernel/` (incl. `linux-6.12-kspp-signed-modules.config`), `image/`, `benchmarks/`, all `scripts/*.sh` (`build-kernel.sh`, `build-ntpd-rs.sh`, `build-erofs-verity.sh`, `build-sysext.sh`, `build-uki-disk.sh`, `run-qemu-poc1.sh`, `run-poc1-functional.sh`, `run-dogfood-e2e.sh`, `run-sysext-e2e.sh`, `run-v020-substrate-e2e.sh`), and `https://fike.github.io/ibitus-os/docs/` cross-links, distinguishing verified QEMU/KVM results from PoC-2..5 planned gates.
6. **Unified Gates Before Commit or Release:**
   - Pre-PR gate: `./scripts/verify.sh --strict` (SPDX headers, `bash -n`, `shellcheck`, harness parity, `./image/verify-manifest.sh`, all script `--dry-run` checks, and `uirapia scan .`)
   - Pre-release parity gate: `./scripts/release-check.sh --tag vX.Y.Z` (OpenSSF files, SHA-pinned workflow audit, DCO history, Markdown link validation, SARIF 2.1.0 validation)
7. **Git Hygiene:** Use Conventional Commits with DCO sign-off (`git commit -s`).
