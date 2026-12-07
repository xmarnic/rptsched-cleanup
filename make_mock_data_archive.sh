#!/bin/bash
# Run on the production server. Archives the folders rptsched-cleanup's
# tools need (Rptsched, Logs/Report, Logs/Hist) into a single tarball
# whose contents are rooted at mock-data/ -- the same layout as a real
# Unicorn install root, so locally you can point any of the wrappers at
# it with --unicorn-root ./mock-data.
#
# Logs are limited to the last LOG_YEARS years, matching the tools'
# default --years window -- older months would never be read and are
# most of the bulk.
#
# Read-only against UNICORN_ROOT: tar stores symlinks as symlinks (never
# follows them), and the only filesystem writes are the archive itself
# (written under a temp name and mv'd into place on success) plus a
# PID-named scratch file alongside it, both cleaned up on exit.
set -uo pipefail

UNICORN_ROOT=/software/WYLD/Unicorn
DEST_DIR=/software/WYLD/Nic
ARCHIVE="$DEST_DIR/mock-data.tar.gz"
LOG_YEARS=3

for d in Rptsched Logs/Report Logs/Hist; do
    if [ ! -d "$UNICORN_ROOT/$d" ]; then
        echo "Expected directory missing: $UNICORN_ROOT/$d" >&2
        exit 2
    fi
done

CUTOFF=$(date -d "$LOG_YEARS years ago" +%Y%m) || exit 2
# No mktemp: the box's PATH may resolve it to a vendor tool with
# different usage. A PID-based name in our own destination dir needs
# nothing but the shell.
LIST="$DEST_DIR/.mock-data-list.$$"
TMP_ARCHIVE="$ARCHIVE.in-progress.$$"
cleanup() {
    rm -f "$LIST"
    rm -f "$TMP_ARCHIVE"
}
trap cleanup EXIT

# Emit "<subdir>/<basename>" (NUL-terminated) for each log file whose
# leading YYYYMM (monthly files) or YYYYMMDD (daily files) falls within
# the window.
collect_recent() {
    local subdir=$1
    local f base month
    for f in "$UNICORN_ROOT/$subdir"/*; do
        [ -f "$f" ] || continue
        base=$(basename "$f")
        case "$base" in
            *.log|*.log.Z|*.hist|*.hist.Z) ;;
            *) continue ;;
        esac
        month=${base:0:6}
        case "$month" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$month" -ge "$CUTOFF" ]; then
            printf '%s/%s\0' "$subdir" "$base"
        fi
    done
}

{
    printf 'Rptsched\0'
    collect_recent Logs/Report
    collect_recent Logs/Hist
} > "$LIST"

# nice/ionice: this runs on a live ILS box -- take CPU and disk only when
# nothing else wants them. Wall-clock time matters less than Symphony
# staying responsive.
#
# --verbatim-files-from --null: member names come from our NUL-delimited
# list literally -- no line-splitting, no line parsed as a tar option.
nice -n 19 ionice -c3 tar -czf "$TMP_ARCHIVE" -C "$UNICORN_ROOT" \
    --transform='s,^,mock-data/,S' \
    --warning=no-file-changed \
    --verbatim-files-from --null -T "$LIST"
rc=$?

# Live directories change under tar's feet (schedlist, the current
# month's report log), which makes tar exit 1 ("some files differ")
# despite producing a perfectly usable archive. For mock-data snapshot
# purposes that's success; only 2+ is a real failure.
if [ "$rc" -ge 2 ]; then
    echo "tar failed (exit $rc)" >&2
    exit "$rc"
fi

# Only replace the previous snapshot once the new one is complete --
# mv within the same filesystem is atomic, so a killed run never leaves
# a half-written mock-data.tar.gz behind.
mv -f "$TMP_ARCHIVE" "$ARCHIVE"
echo "Wrote $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
