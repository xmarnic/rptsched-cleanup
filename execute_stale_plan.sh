#!/bin/bash
# The planned stale-template quarantine, as one command. Run on the
# production server from wherever the repo is checked out:
#
#   bash execute_stale_plan.sh /path/to/quarantine-dir
#
# What it does:
#   1. detect + --report with the agreed conservative flag set and
#      --years 2 (see analysis/analyze.py and rpt-exclude-notes.txt),
#      teeing the report to REPORT_OUT for the audit trail.
#   2. Prints the summary, then asks for a typed "quarantine" before
#      executing -- so the review step can't be skipped by accident.
#   3. --execute quarantines (move, never delete) into QUARANTINE_DIR.
#      Rollback per run: --restore RUN_DIR (see CLAUDE.md).
#
# RPTSCHED_UNICORN_ROOT must point at the Unicorn install root (or be
# exported beforehand). REPORT_OUT defaults to a timestamped file in the
# current directory; override with the REPORT_OUT env var.
set -uo pipefail
cd "$(dirname "$0")"

QUARANTINE_DIR=${1:-}
if [ -z "$QUARANTINE_DIR" ]; then
    echo "usage: bash execute_stale_plan.sh QUARANTINE_DIR" >&2
    exit 2
fi
if [ -z "${RPTSCHED_UNICORN_ROOT:-}" ]; then
    echo "RPTSCHED_UNICORN_ROOT is not set (e.g. /software/WYLD/Unicorn)" >&2
    exit 2
fi

FLAGS=(
    --years 2
    # Owner exclusions from rpt-exclude-notes.txt.
    --exclude-owner WSLACQMGR --exclude-owner EXTRACTREPORTS --exclude-owner PATRONPURGE
    --exclude-owner-regex 'WSL$' --exclude-owner-regex '^CAMP' --exclude-owner-regex '^(ALBY|NATR)'
    --exclude-owner-regex 'ACQ'
    # Source exclusions from rpt-exclude-notes.txt, plus the
    # acquisitions-manager review (2026-12-07): fundcyclelist,
    # fundorderlst (the actual report_source spelling -- the manager's
    # "fundorderlist" doesn't exist in schedlist), and closeorders are
    # confirmed exclusions. Everything else from the question list
    # (serclaimntc, invoicelist, orderlinelist, serctlnovendor,
    # serorderx12, xxtoonorder) was cleared for removal -- not excluded.
    --exclude-report-source spineid --exclude-report-source collectiondata
    --exclude-report-source purgeorders --exclude-report-source longoverdue
    --exclude-report-source closeorders --exclude-report-source fundcyclelist
    --exclude-report-source fundorderlst
    --exclude-report-source-regex '^roll' --exclude-report-source-regex 'discard'
    --exclude-report-source-regex 'bibload|orderload'
)

REPORT_OUT=${REPORT_OUT:-stale-report-$(date +%Y%m%d_%H%M%S).txt}

echo "=== Step 1: detect + report (writes $REPORT_OUT) ==="
python3 quarantine_stale_templates.py "${FLAGS[@]}" --report | tee "$REPORT_OUT"
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "detect/report failed (exit $rc)" >&2
    exit "$rc"
fi

echo
echo "Review the report above (also saved to $REPORT_OUT)."
printf "Type 'quarantine' to proceed: "
read -r confirm
if [ "$confirm" != "quarantine" ]; then
    echo "Aborted -- nothing was quarantined. Re-run when ready."
    exit 1
fi

echo "=== Step 2: execute (quarantine into $QUARANTINE_DIR) ==="
python3 quarantine_stale_templates.py --quarantine-dir "$QUARANTINE_DIR" "${FLAGS[@]}" --execute
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "execute failed (exit $rc) -- see output above; nothing may have" >&2
    echo "been written, or re-run --restore on the run dir if one was created" >&2
    exit "$rc"
fi

echo
echo "Done. Rollback: python3 quarantine_stale_templates.py --quarantine-dir $QUARANTINE_DIR --restore RUN_DIR"
