# Remove community-script support — design

Date: 2026-11-29 · Status: approved 2026-11-29

## Intent

pve-updater is the owner's personal tool now (decided 2026-11-29: public repo, 0 stars/forks, only the owner's issues). The
lab has no Community-Scripts installs left (all migrated to apt/Docker, 2026-11-28), so the community-script code is dead weight:
~300 lines of the script, most of the test suite and README, and every new feature has to fit around it. Remove it; keep a
warning so an app installed that way later never silently goes un-updated.

## Goals

- Delete: running `/usr/bin/update` and everything that exists only for it.
- Keep: apt/apk (host + CTs), *arr version report, Docker, hooks, exclusions, kept-config report, ntfy push, signal handling,
  self-update.
- Warn when a CT has `/usr/bin/update`: card line `⚠ COMMUNITY SCRIPT FOUND — not run; update <slug or "this app"> by hand
  or move it off community scripts`, and the CT listed under `SKIPPED — NEEDS ACTION` (check and apply). Nothing executed.

## Non-goals

- Replacing what community scripts did for other people's setups (portability is no longer a goal).
- Changing apt, Docker or *arr report behaviour beyond the wording below.

## Anti-goals

- Any CT silently skipped: a found `/usr/bin/update` must show on the card and the board.
- Losing the generic safety code the Homebridge step needs (snapshot → evidence → stop → `zfs rollback -r` → start → wait).

## Approaches

- **Trim run, keep a detection warning (chosen, user 2026-11-29).**
- Trim everything including detection: smaller, but an app installed via a community script later would just never update
  with no hint. Rejected.
- Keep as is: dead code + test weight forever. Rejected.

## What goes

- Check step 3 (entrypoint read is reduced to an existence + slug read for the warning), the major-version guard
  (`arr_marker`, `arr_hold*`, `arr_by_cs`, `major_ahead`, `guard_reason`, `TARGET UNKNOWN`/`GUARD NOT APPLIED`/`WITHHELD`),
  `ARR_PROBE`'s `/root/.<app>` marker + `started` log read + `ARR_ONLY`, the post-update *arr re-check in act_ct.
- act_ct step 3 entirely (snapshot `@pve-update-<run>`, `yes |` runner, 300 s timeout, `HOME`/`CI` env, low-disk and
  OS-mismatch skips, `cs_recover`). Its generic rollback machinery is removed here and re-introduced, generalised, by the
  Homebridge change (from git history), so no uncalled code ships; both changes go out in one signed release.
- State/result fields: `ct_community`, `TOTAL_COMMUNITY` (results column 2, `tally_results`, board `CS N community-script CTs`),
  `has_update update_cmd cs_ds guard_reason arr_by_cs`, and `arr_apps arr_offered arr_behind` if only the re-check used them.
- `C_CS` colour; `C_RBK` stays for Homebridge.
- *arr report path line: built-in auto → "updates itself"; package mechanism → unchanged; else → "No automatic update path".
- README: community-script feature, guard, low-disk, rollback, P4/P5 wording; header comment steps renumbered.
- Tests: scenarios that exist only for community scripts (1–6, 14, 15, 17–20) are deleted; the fake CT's default becomes
  "no community script" and the generic scenarios (7–13, 16, 21–28) must still pass. New: CT with `/usr/bin/update` → warning
  + `SKIPPED — NEEDS ACTION`, script never executed (fake tripwire). Signal scenarios (19/20) need a slow step: rebuild them on a
  slow fake apt run if feasible, else drop and note it (the Homebridge change adds a slow npm step to hang them on).

## Left to the builder

Exact wording, how the slug is read for the warning (reuse the existing `SCRIPT_SLUG`/`/ct/<slug>.sh` parse), result-column
renumbering, README edits.

## Follow-ups (owner, after release)

- Issue #4 (Sonarr v5 vs community script pinned to v4) becomes moot — close it (ask first; outward-facing).
- Lab runbook: drop the pve-update community-script notes (Known gap, 300 s timeout, `/var/log/pve-update/` retention).
