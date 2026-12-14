<!-- SPDX-License-Identifier: Apache-2.0 -->

## Linked Issue

Closes #

## Summary

- Describe the kernel config, image manifest, build pipeline, or benchmark change concisely.

## Verification Checklist

- [ ] Commits are signed off with Developer Certificate of Origin (`git commit -s`)
- [ ] `bash -n` and `shellcheck` pass on all shell scripts
- [ ] `./image/verify-manifest.sh` passes with zero missing KSPP or forbidden desktop flags
- [ ] `./scripts/build-erofs-verity.sh --dry-run` and `./scripts/run-qemu-poc1.sh --dry-run` pass
- [ ] `uirapia scan .` reports zero findings
