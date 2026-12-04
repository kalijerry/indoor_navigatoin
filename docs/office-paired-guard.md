# Opt-in office replay guard

Use this **after** a trusted, commit-pinned, natural cold-start office replay. It does not run
localization or authorize a merge. No changes to Lab workflows, default replay, or thresholds.
Use the reviewed replay scorer that checks the **first** room crossing against held-out visual
truth and counts moving plateaus. Truth must not enter localization; camera and BLE are off.
The aggregate file does not authenticate the scorer, input sessions or run provenance. Check
the job and its scorer revision, and take expected counts from the approved manifest / field
checklist, **not** from the report under review.

```sh
python3 tools/lab/office_wall_replay.py --baseline "$BASE_SHA" --candidate "$HEAD_SHA" \
  --runs 3 --extra-live tools/lab/office-live-extra.txt --format json > "$REPORT"
python3 tools/lab/office_paired_guard.py "$REPORT" --baseline "$BASE_SHA" --candidate "$HEAD_SHA" \
  --dev-live "$EXPECTED_DEV_LIVE" --extra-live "$EXPECTED_EXTRA_LIVE" --runs 3 --entries 2
```

The first command must be run with authorized access, from the reviewed scorer checkout.
Use full commit SHAs. Default seed and transition counts are 3 and 2 (two transitions
replayed three times are not six independent walks). A Markdown summary, prepare-only
or skipped replay, stale SHA, candidate worktree, partial cohort, or missing metric is
not acceptance. An older scorer without visual or R3 aggregates returns nonzero by design.

- **Per cohort:** no increased >3 m jumps and no coverage drop exceeding 1 percentage point.
  Coverage in this JSON is rounded to 0.1 percentage points; if the possible raw delta
  straddles the limit the result is UNKNOWN, not a pass. The checker prints before/after
  median and P90 error, flags any increases for human review, and prints the signed change
  in fused/PDR length ratio (PDR is not ground truth). It does not invent thresholds
  for these three metrics. Dev-only visual error can be explicitly unavailable when both
  revisions have zero reference sessions; extra must have scored truth.
- **Natural R3:** all expected strict entries must pass. At least one baseline moving plateau
  must reproduce, every one must clear in paired candidate windows, and there must be zero
  candidate plateaus on the same fixture, including newly appearing stalls. Known-start
  controls, recorded UI, and localization diagnostics cannot satisfy this check.

Exit 0 only when all three checks pass. FAIL or UNKNOWN exits 1. A pass does not establish
cross-venue accuracy or absence of all regressions: read the per-cohort figures and check
the other requested regression tests, including challenger handoffs, separately.
