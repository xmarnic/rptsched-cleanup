#!/usr/bin/env python3
"""
Pre-execution data analysis for the stale-template cleanup.

Categorizes EVERY manual (frequency_flag == "n") template in the mirror
into exactly one bucket, using the same rptsched_lib logic detection
uses, so this matches what the tools would do at --years 2:

  removal-candidate   -- would be quarantined
  excluded-owner      -- kept: owner matched an exclusion flag
  excluded-source     -- kept: report_source matched an exclusion flag
  active-in-window    -- kept: activity found in logs within 2 years
  recency-floor       -- kept: created within 2 years (too new to judge)

Outputs:
  summary.md                  -- human-readable overview
  templates_analysis.csv      -- one row per manual template, all buckets
  removal_candidates.csv      -- just the removal set, with filenames
"""
import csv
import re
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from rptsched_lib.activity_index import is_active
from rptsched_lib.stale_candidates import build_index
from rptsched_lib.templates import (
    DATETIME_FORMAT,
    _created_within_window,
    _group_files_by_id,
    is_value_excluded,
    years_before,
)

ROOT = Path("mock-data-decoded")
YEARS = 2
OUT = Path("analysis")

CACHE_PATH = (
    Path.home() / ".local/state/rptsched-cleanup/stale_templates/activity_index_cache.json"
)

# The flag set from rpt-exclude-notes.txt plus the acquisitions-manager
# review of 2026-12-07: fundcyclelist, fundorderlst (actual spelling;
# "fundorderlist" doesn't exist), and closeorders are confirmed
# exclusions; the other question cases were cleared for removal.
EXCLUDE_OWNERS = ["WSLACQMGR", "EXTRACTREPORTS", "PATRONPURGE"]
EXCLUDE_OWNER_REGEXES = ["WSL$", "^CAMP", "^(ALBY|NATR)", "ACQ"]
EXCLUDE_SOURCES = [
    "spineid", "collectiondata", "purgeorders", "longoverdue",
    "closeorders", "fundcyclelist", "fundorderlst",
]
EXCLUDE_SOURCE_REGEXES = ["^roll", "discard", "bibload|orderload"]


def categorize(threshold, activity_index, file_groups):
    compiled_owner = [re.compile(p, re.IGNORECASE) for p in EXCLUDE_OWNER_REGEXES]
    compiled_source = [re.compile(p, re.IGNORECASE) for p in EXCLUDE_SOURCE_REGEXES]
    rows = []
    with (ROOT / "Rptsched" / "schedlist").open() as f:
        for line in f:
            raw = line.rstrip("\n")
            if not raw.strip():
                continue
            fields = raw.split("|")
            template_id, report_source, description, frequency_flag, created, last_run, owner = (
                fields[0], fields[1], fields[2], fields[3], fields[4], fields[5], fields[6]
            )
            if frequency_flag != "n":
                continue
            if is_value_excluded(owner, EXCLUDE_OWNERS, compiled_owner):
                category = "excluded-owner"
            elif is_value_excluded(report_source, EXCLUDE_SOURCES, compiled_source):
                category = "excluded-source"
            elif is_active(activity_index, report_source, description, owner):
                category = "active-in-window"
            elif _created_within_window(created, threshold):
                category = "recency-floor"
            else:
                category = "removal-candidate"
            rows.append({
                "id": template_id,
                "report_source": report_source,
                "description": description,
                "owner": owner,
                "created": created,
                "category": category,
                "filenames": ";".join(file_groups.get(template_id, [])),
            })
    return rows


def main():
    today = datetime.now()
    threshold = years_before(today, YEARS)
    OUT.mkdir(exist_ok=True)

    print("Building activity index (2-year window, warm cache)...")
    activity_index = build_index(
        ROOT / "Logs" / "Report", ROOT / "Logs" / "Hist",
        years=YEARS, today=today, index_cache_path=CACHE_PATH,
    )
    file_groups = _group_files_by_id(ROOT / "Rptsched")
    rows = categorize(threshold, activity_index, file_groups)

    fieldnames = ["id", "report_source", "description", "owner", "created", "category", "filenames"]
    with (OUT / "templates_analysis.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    removal = [r for r in rows if r["category"] == "removal-candidate"]
    with (OUT / "removal_candidates.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(removal)

    counts = {}
    for r in rows:
        counts[r["category"]] = counts.get(r["category"], 0) + 1
    removal_files = sum(len(r["filenames"].split(";")) if r["filenames"] else 0 for r in removal)

    summary_lines = [
        "# Stale-template cleanup — pre-execution analysis",
        "",
        "Generated: {} (local mirror: {}, activity window: {} years)".format(
            today.strftime("%Y-%m-%d %H:%M"), ROOT, YEARS),
        "",
        "## Totals",
        "",
        "| category | templates | meaning |",
        "|---|---:|---|",
    ]
    meanings = {
        "removal-candidate": "would be quarantined",
        "excluded-owner": "kept — owner excluded (notes/ACQ review)",
        "excluded-source": "kept — report_source excluded",
        "active-in-window": "kept — activity in logs within window",
        "recency-floor": "kept — created within window",
    }
    total = len(rows)
    for cat in ["removal-candidate", "excluded-owner", "excluded-source", "active-in-window", "recency-floor"]:
        n = counts.get(cat, 0)
        summary_lines.append("| {} | {} ({}%) | {} |".format(cat, n, round(100.0 * n / total, 1), meanings[cat]))
    summary_lines += [
        "| **total manual templates** | {} | |".format(total),
        "",
        "Removal set: {} templates, {} companion files.".format(len(removal), removal_files),
        "",
        "Files:",
        "- `templates_analysis.csv` — every manual template, one row each, with category",
        "- `removal_candidates.csv` — just the removal set, with companion filenames",
    ]
    (OUT / "summary.md").write_text("\n".join(summary_lines) + "\n")
    print("\n".join(summary_lines))


if __name__ == "__main__":
    main()
