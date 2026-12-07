# Pre-decoded Logs/Hist mirrors — design

## Status

New capability. Touches only how `rptsched_lib/hist_log.py` (and its one
caller in `activity_index.py`) ingests hist files. Production behavior
against raw `.hist`/`.hist.Z` is unchanged. Companion tooling already
shipped: `make_mock_data_decoded_archive.sh` (repo root) produces the
mirror this design consumes.

## Why

Stale-template detection decodes `Logs/Hist/` through Symphony's
`logprint | translate` binaries. Those exist only on the production
server, and reproducing them on a dev machine proved to be a
dependency rabbit hole (Oracle OCI client, `dlopen`ed data libraries,
Symphony env vars) that was abandoned in favor of decoding at extract
time, on the server, where the pipeline natively works.

`make_mock_data_decoded_archive.sh` therefore ships a mirror
(`mock-data-decoded/`) whose `Logs/Hist/` contains, per in-window month:

```
202611.hist.decoded      <- from 202611.hist.Z (compression suffix normalized away)
202612.hist.decoded      <- from 202612.hist
20261207.hist.decoded    <- daily file, same handling
```

Each is the plain-text output of
`zcat/cat <file> | grep -aE '\^S[0-9]+g[ehgku]' | logprint | translate`
— i.e. exactly what `hist_log.decode()` would have produced locally,
including the `.report/.title/.end` logprint banner. Side benefits,
deliberate in the extract script's design: the mirror drops the ~98% of
hist lines that are circulation/patron/staff transactions (smaller, and
less sensitive data on dev machines), and local detection skips the
decode step entirely.

Today the tools can't read this mirror: `find_hist_files` only globs
`*.hist`/`*.hist.Z`, and the ingest path always runs the decode
subprocess. On a dev machine that means detection against
`mock-data-decoded/` finds no hist files at all — and would fail the
`EmptyLogDirectoryError` guard — or, if pointed at raw files, dies on
the missing `logprint` binary.

## Design

Three changes, all in `rptsched_lib/`, plus tests and docs.

### 1. `find_hist_files` accepts `.decoded`

Glob `*.hist.decoded` in addition to `*.hist` and `*.hist.Z`.
`_file_month` needs no change: it keys on the stem before the first
dot, which is `YYYYMM` or `YYYYMMDD` in both raw and decoded names
(the extract script normalizes compression suffixes away, so a decoded
name never carries `.Z`/`.gz`).

Mixed directories (raw + decoded side by side) are legal; each file is
ingested by its own suffix. Production dirs are raw-only, dev mirrors
are decoded-only in practice, but nothing enforces that.

### 2. One ingest helper that skips decode for `.decoded`

Both ingest call sites currently duplicate
`filter_raw_lines(_read_lines(path))` → `decode(...)`:
`hist_log.scan_hist_logs` and
`activity_index._cached_hist_file_entries`. Introduce a single
`hist_log.decoded_text_from_file(hist_path)`:

- `*.hist.decoded` → return the file's text verbatim (it is already
  `logprint | translate` output; `_read_lines` already reads it as
  plain text since its suffix isn't `.Z`).
- anything else → existing behavior: read (zcat if `.Z`), pre-filter
  raw lines, `decode()`.

Both call sites switch to the helper. No other behavior moves:
`parse_decoded_records` already discards the banner block and
non-usage commands, so feeding it a whole decoded month (banner
included) is safe — verified against the real mirror.

### 3. Everything downstream untouched

- `activity_index` caching keys on file name + mtime; `.decoded` files
  get their own cache entries with no format change.
- `_ensure_log_dirs_not_empty` sees `.decoded` files via
  `find_hist_files`, so the wrong-path guard keeps working against a
  decoded mirror.
- No CLI/flag changes; pointing any tool at a decoded mirror is just
  `--unicorn-root ./mock-data-decoded` (or the individual dirs).

### Doc/comment sweep

- `hist_log.decode`'s docstring ("not available in this dev
  environment") stays true for raw files but should note the
  `.decoded` alternative.
- CLAUDE.md "Local data for testing" gains a `mock-data-decoded/`
  bullet: what it is, that it's gitignored, and that it's produced by
  `make_mock_data_decoded_archive.sh` on the server.

## Explicit non-goals

- **Parsing raw hist directly** (the "map" idea — replacing
  `logprint | translate` with a local raw-format parser). The raw
  3-year `mock-data/` mirror is retained as the reference corpus for
  that future work. `.decoded` support is the bridge, not the
  destination, and should be designed to become the minority path if
  raw parsing lands.
- **Changing what the extract script ships** (window length, filter
  pattern, naming). Those are extract-script concerns; the tools
  accept the format as specified above.
- **Production behavior.** Detection on the server still decodes raw
  hist live; `.decoded` never appears there.

## Testing

- `find_hist_files`: unit tests for `.decoded` discovery, the
  `since` month filter on both 6- and 8-digit decoded names, and
  mixed raw+decoded dirs.
- `decoded_text_from_file`: a `.decoded` input returns file content
  with **zero** subprocess calls (assert `subprocess.run` is never
  invoked — this is the property that makes dev machines work, so
  test it explicitly); a raw input still goes through filter+decode
  (existing mocked-subprocess tests cover this).
- End-to-end parse: a real sample block harvested from
  `mock-data-decoded/Logs/Hist/*.decoded` (banner + a few records) as
  a fixture through `scan_hist_logs`, asserting the expected
  `(report_source, description, owner)` keys land in the index.
- Full pipeline: `quarantine_stale_templates.py --unicorn-root
  ./mock-data-decoded --report` runs locally to completion (this is
  the acceptance test; the existing real-data integration suite
  keyed on `rptsched/` is a separate fixture and unaffected).
