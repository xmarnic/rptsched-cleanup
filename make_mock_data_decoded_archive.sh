#!/bin/bash
# Run on the production server, from a shell with the normal Symphony
# environment (logprint/translate must work -- see the pre-flight check
# below). Like make_mock_data_archive.sh, but Logs/Hist is shipped
# DECODED: each in-window hist file is run through the standard
# pipeline (filter to report-schedule command lines, then
# logprint | translate) and the archive carries "*.hist.decoded" plain
# text instead of the raw .hist/.hist.Z files. The result is a mirror
# that rptsched-cleanup can run against on a machine with no Symphony
# binaries -- and that drops the ~98% of hist lines (circulation,
# patron, staff transactions) the tools never read.
#
# Logs are limited to the last LOG_MONTHS months (see the note at
# LOG_MONTHS below for why 36 specifically).
#
# Read-only against UNICORN_ROOT. The only writes are inside DEST_DIR:
# a staging tree and PID-named scratch files (cleaned up on exit), and
# the archive itself, written under a temp name and mv'd into place on
# success.
set -uo pipefail

UNICORN_ROOT=/software/WYLD/Unicorn
DEST_DIR=/software/WYLD/Nic
ARCHIVE="$DEST_DIR/mock-data-decoded.tar.gz"
TREE=mock-data-decoded
# 36 months matches the tools' default --years 3 window, so a local
# --report against this mirror sees the same activity window production
# detection would (a shorter window would over-report staleness for
# templates last active within the gap).
LOG_MONTHS=36

# Same report-schedule command-code filter rptsched_lib/hist_log.py
# uses (RAW_COMMAND_CODE_PATTERN) -- keep these in sync.
FILTER='\^S[0-9]+g[ehgku]'

for d in Rptsched Logs/Report Logs/Hist; do
    if [ ! -d "$UNICORN_ROOT/$d" ]; then
        echo "Expected directory missing: $UNICORN_ROOT/$d" >&2
        exit 2
    fi
done
command -v logprint >/dev/null 2>&1 || { echo "logprint not found in PATH -- run from a Symphony shell" >&2; exit 2; }
command -v translate >/dev/null 2>&1 || { echo "translate not found in PATH -- run from a Symphony shell" >&2; exit 2; }

CUTOFF=$(date -d "$LOG_MONTHS months ago" +%Y%m) || exit 2
LIST="$DEST_DIR/.mock-data-list.$$"
STAGING="$DEST_DIR/.mock-data-staging.$$"
TMP_ARCHIVE="$ARCHIVE.in-progress.$$"
cleanup() {
    rm -f "$LIST"
    rm -rf "$STAGING"
    rm -f "$TMP_ARCHIVE"
}
trap cleanup EXIT
mkdir -p "$STAGING/Logs/Hist" || exit 2

# in_window BASENAME: true for log/hist files (any supported
# compression) whose leading YYYYMM (monthly) or YYYYMMDD (daily) falls
# within the window.
in_window() {
    local base=$1 month
    case "$base" in
        *.log|*.log.Z|*.log.gz|*.hist|*.hist.Z|*.hist.gz|*.hist.bz2|*.hist.xz) ;;
        *) return 1 ;;
    esac
    month=${base:0:6}
    case "$month" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$month" -ge "$CUTOFF" ]
}

# Emit "<subdir>/<basename>" (NUL-terminated) for each in-window Logs/Report
# file -- those ship raw (they're plain text already).
collect_recent() {
    local subdir=$1
    local f base
    for f in "$UNICORN_ROOT/$subdir"/*; do
        [ -f "$f" ] || continue
        base=$(basename "$f")
        if in_window "$base"; then
            printf '%s/%s\0' "$subdir" "$base"
        fi
    done
}

# Stream-decompress one log file to stdout, whatever its compression
# (or none). Streaming avoids ever landing an extracted copy on disk.
stream_decompress() {
    case "$1" in
        *.Z|*.gz) zcat -- "$1" ;;
        *.bz2)    bzcat -- "$1" ;;
        *.xz)     xzcat -- "$1" ;;
        *)        cat -- "$1" ;;
    esac
}

# Decode one hist file to plain text under the staging tree. Empty
# months (no report-schedule lines) produce an empty .decoded file,
# not an error.
decode_hist() {
    local src=$1 base filtered rc
    base=$(basename "$src")
    for ext in .Z .gz .bz2 .xz; do
        base=${base%$ext}
    done
    filtered="$STAGING/.filtered"
    stream_decompress "$src" | grep -aE "$FILTER" > "$filtered"
    rc=$?
    # grep: 0 = matched, 1 = no report-schedule lines this month (fine),
    # 2+ = real error.
    if [ "$rc" -gt 1 ]; then
        echo "filtering failed (exit $rc): $src" >&2
        return 1
    fi
    if [ -s "$filtered" ]; then
        logprint < "$filtered" | translate > "$STAGING/Logs/Hist/$base.decoded" || {
            echo "logprint|translate failed on $src -- is the Symphony environment loaded?" >&2
            return 1
        }
    else
        : > "$STAGING/Logs/Hist/$base.decoded"
    fi
}

# Pre-flight: prove the decode pipeline works in this shell on a real
# production line before committing to hours of decoding. Failure here
# almost always means the Symphony environment isn't loaded.
SAMPLE=$(grep -ahE -m1 "$FILTER" "$UNICORN_ROOT"/Logs/Hist/*.hist 2>/dev/null | head -1)
if [ -z "$SAMPLE" ]; then
    for f in "$UNICORN_ROOT"/Logs/Hist/*.hist.*; do
        [ -f "$f" ] || continue
        SAMPLE=$(stream_decompress "$f" | grep -aE -m1 "$FILTER" || true)
        [ -n "$SAMPLE" ] && break
    done
fi
if [ -z "$SAMPLE" ]; then
    echo "No report-schedule lines found in any hist file -- unexpected; refusing to proceed" >&2
    exit 2
fi
if [ -z "$(printf '%s\n' "$SAMPLE" | logprint | translate)" ]; then
    echo "logprint|translate produced no output on a real hist line." >&2
    echo "Run this script from a shell with the Symphony environment loaded." >&2
    exit 2
fi

{
    printf 'Rptsched\0'
    collect_recent Logs/Report
} > "$LIST"

decoded=0
for f in "$UNICORN_ROOT"/Logs/Hist/*; do
    [ -f "$f" ] || continue
    if in_window "$(basename "$f")"; then
        decode_hist "$f" || exit 2
        decoded=$((decoded + 1))
    fi
done
rm -f "$STAGING/.filtered"
echo "Decoded $decoded hist file(s) within the last $LOG_MONTHS months."

# nice/ionice: live ILS box -- take CPU and disk only when nothing else
# wants them.
#
# Member list (-T) covers Rptsched + Logs/Report relative to
# UNICORN_ROOT; staging contributes Logs/Hist/*.decoded. The single
# --transform prefixes both with the tree root.
nice -n 19 ionice -c3 tar -czf "$TMP_ARCHIVE" \
    --transform="s,^,$TREE/,S" \
    --warning=no-file-changed \
    -C "$UNICORN_ROOT" --verbatim-files-from --null -T "$LIST" \
    -C "$STAGING" Logs
rc=$?

# Live directories change under tar's feet, making tar exit 1 ("some
# files differ") despite a usable archive; only 2+ is a real failure.
if [ "$rc" -ge 2 ]; then
    echo "tar failed (exit $rc)" >&2
    exit "$rc"
fi

mv -f "$TMP_ARCHIVE" "$ARCHIVE"
echo "Wrote $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
