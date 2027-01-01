#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs poc1-gate.toml PQ-mTLS RPC, forced oquenad restart, and TLS rotation soaks
# using ibitus-os's crates/ibctl/tests/poc1_soak.rs harness against a real oquenad binary.
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IBITUS_OS_DIR="${IBITUS_OS_DIR:-${REPO_ROOT}/../ibitus-os}"
GATE_TOML="${REPO_ROOT}/benchmarks/poc1-gate.toml"

DRY_RUN=0
PROFILE="accelerated"
REPORT_JSON="${REPO_ROOT}/out/poc1-soak-report.json"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--profile smoke|accelerated|timed-watcher|full-24h] [--report-json PATH]

Executes benchmarks/poc1-gate.toml PQ-mTLS RPC soak, forced SIGKILL oquenad restarts, and
atomic TLS rotation soaks against the real release oquenad binary.
EOF
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: $1 requires a non-empty argument" >&2
        usage >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --profile)
            require_arg "$@"
            PROFILE="$2"
            shift 2
            ;;
        --report-json)
            require_arg "$@"
            REPORT_JSON="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "${PROFILE}" in
    smoke|accelerated|timed-watcher|full-24h)
        ;;
    *)
        echo "ERROR: invalid --profile '${PROFILE}' (expected smoke|accelerated|timed-watcher|full-24h)" >&2
        exit 2
        ;;
esac

case "${REPORT_JSON}" in
    /*) ;;
    *) REPORT_JSON="$(pwd)/${REPORT_JSON}" ;;
esac

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would parse ${GATE_TOML}, build release oquenad in ${IBITUS_OS_DIR}, and run ibctl::poc1_soak::poc1_soak_full_gate (profile=${PROFILE}, report=${REPORT_JSON})"
    exit 0
fi

if [ ! -f "${GATE_TOML}" ]; then
    echo "ERROR: gate file missing at ${GATE_TOML}" >&2
    exit 1
fi
if [ ! -d "${IBITUS_OS_DIR}" ]; then
    echo "ERROR: ibitus-os workspace not found at ${IBITUS_OS_DIR}" >&2
    exit 1
fi

for req in cargo python3; do
    if ! command -v "${req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${req}'" >&2
        exit 1
    fi
done

mkdir -p "$(dirname "${REPORT_JSON}")"
echo "==> Building release oquenad in ${IBITUS_OS_DIR}"
(
    cd "${IBITUS_OS_DIR}"
    cargo build --release --locked -p oquenad
)

OQUENAD_BIN="${IBITUS_OS_DIR}/target/release/oquenad"
if [ ! -x "${OQUENAD_BIN}" ]; then
    echo "ERROR: expected release oquenad binary at ${OQUENAD_BIN}" >&2
    exit 1
fi

echo "==> Running poc1_soak_full_gate (profile=${PROFILE})"
(
    cd "${IBITUS_OS_DIR}"
    IBITUS_POC1_GATE_TOML="${GATE_TOML}" \
    IBITUS_OQUENAD_BIN="${OQUENAD_BIN}" \
    IBITUS_SOAK_PROFILE="${PROFILE}" \
    IBITUS_SOAK_REPORT_JSON="${REPORT_JSON}" \
        cargo test --release --locked -p ibctl --test poc1_soak poc1_soak_full_gate -- --ignored --nocapture
)

python3 - "${REPORT_JSON}" <<'PY'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    r = json.load(fh)
rpc = r["rpc_soak"]
lat = rpc["latency"]
rst = r["forced_restarts"]
tls = r["tls_rotation"]
assert lat["p99_us"] < 15_000, f"p99 latency >= 15ms PoC-1 gate: {lat['p99_us']} us"
print(
    f"PASS [poc1-soak profile={r['profile']}]: "
    f"rpc={rpc['total_calls']} calls ({rpc['errors']} err, {rpc['rpc_per_sec']:.0f} rps, "
    f"p50={lat['p50_us']}us p95={lat['p95_us']}us p99={lat['p99_us']}us p99.9={lat['p99_9_us']}us max={lat['max_us']}us, "
    f"fd={rpc['proc_before']['fd_count']}->{rpc['proc_after']['fd_count']}, "
    f"rss={rpc['proc_before']['vm_rss_kib']}->{rpc['proc_after']['vm_rss_kib']} KiB); "
    f"restarts={rst['total_restarts']} ({rst['failures']} fail, "
    f"fd={rst['proc_warmup']['fd_count']}->{rst['proc_last']['fd_count']}, "
    f"rss={rst['proc_warmup']['vm_rss_kib']}->{rst['proc_last']['vm_rss_kib']} KiB); "
    f"tls_rotations={tls['rotations_completed']} (mode={tls['mode']}, probes={tls['handshake_probes']}, "
    f"hs_err={tls['handshake_errors']}, rpc_err={tls['rpc_errors']}, "
    f"fd={tls['proc_before']['fd_count']}->{tls['proc_after']['fd_count']}, "
    f"rss={tls['proc_before']['vm_rss_kib']}->{tls['proc_after']['vm_rss_kib']} KiB)"
)
PY
