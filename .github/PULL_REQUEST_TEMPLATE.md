<!-- SPDX-License-Identifier: Apache-2.0 -->

## Linked Issue

Closes #

## Summary

- Describe the kernel config, image manifest, build pipeline, or benchmark change concisely.

## Verification Checklist

- [ ] Commits are signed off with Developer Certificate of Origin (`git commit -s`)
- [ ] Each commit is an atomic logical change that builds and passes tests independently
- [ ] `./scripts/verify.sh --strict` passes (SPDX, `bash -n`, `shellcheck`, `actionlint`, harness parity, `verify-manifest.sh`, all script `--dry-run` checks, and `uirapia scan .`)
- [ ] Deterministic rootfs/image assembly preserved (no host secrets, shells, or SUID binaries)
