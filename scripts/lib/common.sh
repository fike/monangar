#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Shared shell helpers for Monangar image builders, release packagers, and E2E scripts.

ibitus_reject_symlink_path() {
    local label="$1"
    local raw_path="$2"
    python3 - "${label}" "${raw_path}" <<'PY'
import os
import sys

label, raw = sys.argv[1], sys.argv[2]
if not raw or not raw.strip():
    raise SystemExit(f"ERROR: {label} must not be empty")
if ".." in raw.replace("\\", "/").split("/"):
    raise SystemExit(f"ERROR: refusing {label} containing '..': {raw}")
cleaned = raw.rstrip("/") or "/"
abs_raw = os.path.abspath(cleaned)
probe = "/"
for part in abs_raw.strip("/").split("/"):
    if not part:
        continue
    probe = os.path.join(probe, part)
    if os.path.islink(probe):
        raise SystemExit(f"ERROR: refusing symlink component '{probe}' in {label} '{raw}'")
print(abs_raw)
PY
}

ibitus_validate_safe_dir() {
    local label="$1"
    local raw_path="$2"
    local repo_root="$3"
    local allow_tmp=0
    if [ "${4:-}" = "--allow-tmp" ]; then
        allow_tmp=1
    fi
    python3 - "${label}" "${raw_path}" "${repo_root}" "${allow_tmp}" <<'PY'
import os
import sys

label, raw, repo_root, allow_tmp_s = sys.argv[1:5]
allow_tmp = allow_tmp_s == "1"

if not raw or not raw.strip():
    raise SystemExit(f"ERROR: {label} must not be empty")
if ".." in raw.replace("\\", "/").split("/"):
    raise SystemExit(f"ERROR: refusing {label} containing '..': {raw}")

cleaned = raw.rstrip("/") or "/"
abs_raw = os.path.abspath(cleaned)
probe = "/"
for part in abs_raw.strip("/").split("/"):
    if not part:
        continue
    probe = os.path.join(probe, part)
    if os.path.islink(probe):
        raise SystemExit(f"ERROR: refusing symlink component '{probe}' in {label} '{raw}'")

real = os.path.realpath(abs_raw)
real_repo = os.path.realpath(repo_root)
home = os.path.realpath(os.path.expanduser("~"))

if allow_tmp:
    tmp_roots = [os.path.realpath("/tmp")]
    if os.environ.get("TMPDIR"):
        tmp_roots.append(os.path.realpath(os.environ["TMPDIR"]))
    if real in ("/", home, real_repo):
        raise SystemExit(f"ERROR: refusing dangerous {label} directory: {raw}")
    in_repo = real_repo not in ("/", home) and real.startswith(real_repo + os.sep)
    in_tmp = any(real != t and real.startswith(t + os.sep) for t in tmp_roots)
    if not (in_repo or in_tmp):
        raise SystemExit(
            f"ERROR: {label} must resolve strictly under {real_repo}/ or /tmp/: {raw}"
        )
else:
    in_repo = real_repo not in ("/", home) and real.startswith(real_repo + os.sep)
    blocked = {
        "/", home, real_repo, "/tmp", "/var/tmp",
        "/bin", "/boot", "/dev", "/etc", "/lib", "/lib64",
        "/proc", "/root", "/sbin", "/sys", "/usr", "/var",
    }
    root_only_blocked = {"/", home, real_repo, "/tmp", "/var/tmp"}
    if real in blocked or (
        not in_repo
        and any(real.startswith(b + os.sep) for b in blocked if b not in root_only_blocked)
    ):
        raise SystemExit(
            f"ERROR: refusing unsafe canonical {label} '{raw}' (resolved: '{real}')"
        )
PY
}

ibitus_validate_semver_version() {
    local label="$1"
    local val="$2"
    local pattern="${3:-^[0-9]+\.[0-9]+(\.[0-9]+)?(-[A-Za-z0-9.]+)?$}"
    if [[ ! "${val}" =~ ${pattern} ]]; then
        echo "ERROR: invalid ${label} '${val}' (must match ${pattern})" >&2
        return 1
    fi
}

ibitus_monotonic_now() {
    python3 -c 'import time; print(f"{time.monotonic():.6f}")'
}

ibitus_monotonic_deadline() {
    local secs="$1"
    python3 -c 'import sys, time; print(f"{time.monotonic() + float(sys.argv[1]):.6f}")' "${secs}"
}

ibitus_monotonic_elapsed() {
    local start_ts="$1"
    python3 -c 'import sys, time; print(f"{time.monotonic() - float(sys.argv[1]):.3f}")' "${start_ts}"
}

ibitus_before_deadline() {
    local deadline="$1"
    python3 -c 'import sys, time; sys.exit(0 if time.monotonic() < float(sys.argv[1]) else 1)' "${deadline}"
}

ibitus_write_sparse_partition() {
    local src_img="$1"
    local dst_disk="$2"
    local start_sector="$3"
    python3 - "${src_img}" "${dst_disk}" "${start_sector}" <<'PY'
import sys

src_path, dst_path, start_sector = sys.argv[1], sys.argv[2], int(sys.argv[3])
base_off = start_sector * 512
chunk_size = 1024 * 1024
zeros = b"\x00" * chunk_size
off = 0
with open(src_path, "rb") as src, open(dst_path, "r+b") as dst:
    while True:
        buf = src.read(chunk_size)
        if not buf:
            break
        if (buf != zeros) if len(buf) == chunk_size else any(buf):
            dst.seek(base_off + off)
            dst.write(buf)
        off += len(buf)
PY
}

ibitus_wait_for_log_pattern() {
    local log_file="$1"
    local pattern="$2"
    local deadline="$3"
    local pid="${4:-}"
    while true; do
        if [ -f "${log_file}" ] && grep -Fq "${pattern}" "${log_file}"; then
            return 0
        fi
        if [ -n "${pid}" ] && ! kill -0 "${pid}" 2>/dev/null; then
            if [ -f "${log_file}" ] && grep -Fq "${pattern}" "${log_file}"; then
                return 0
            fi
            return 1
        fi
        if ! ibitus_before_deadline "${deadline}"; then
            return 1
        fi
        sleep 0.2
    done
}
