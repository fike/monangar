# Security Policy

<!-- SPDX-License-Identifier: Apache-2.0 -->

**Monangar** generates immutable rootfs images, kernel lockdown configurations, UEFI Secure Boot UKIs, and `dm-verity` hash trees for **IbitusOS**. Weaknesses in build determinism, manifest enforcement, or kernel hardening directly impact production host integrity and are **P0 priorities**.

## Supported Versions

| Version | Supported |
| :--- | :--- |
| `0.2.x` / `main` | Yes |

## Coordinated Vulnerability Disclosure (CVD)

**Do not open public GitHub issues for suspected security vulnerabilities.**

Please report vulnerabilities privately via **[GitHub Security Advisories (Private Vulnerability Reporting)](https://github.com/fike/monangar/security/advisories/new)**, including:
1. Affected file (`kernel/`, `image/`, `toolchain/`, or `scripts/`).
2. Reproduction steps demonstrating build non-determinism, forbidden binary inclusion, or missing kernel hardening.
3. Impact assessment (for example: Secure Boot cmdline override, SUID binary injection, `dm-verity` bypass, or container build privilege issue).

### Response Targets (OpenSSF Best Practices)
- **Acknowledgement:** within **48 hours**.
- **Triage & Severity Confirmation:** within **5 business days**.
- **Fix & Coordinated Advisory / CVE Publication:** target **14–30 days**.

## In-Scope Security Invariants

- **Kernel Hardening:** Mandatory `CONFIG_SECURITY_LOCKDOWN_LSM=y`, `CONFIG_DM_VERITY=y`, `CONFIG_EROFS_FS=y`, `CONFIG_BPF_LSM=y`, `CONFIG_SECURITY_LANDLOCK=y`, and immutable cmdline `lockdown=integrity cgroup_no_v1=all` (with `kernel.io_uring_disabled=2` enforced by `ipisd`).
- **Immutable Rootfs Guard:** Manifests reject `/bin/sh`, `/bin/bash`, `/usr/sbin/sshd`, `/usr/bin/sudo`, and require `forbid_suid_sgid = true`.
- **No Embedded Signing Keys:** Production Secure Boot / UKI signing keys never reside in this repository.
