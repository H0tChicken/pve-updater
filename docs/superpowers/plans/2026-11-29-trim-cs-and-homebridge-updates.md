# Remove Community Scripts + Homebridge Updates Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Strip community-script support from `pve-update.sh` (keeping a "found, not run" warning), then add a check + apply
step that keeps Homebridge core and its npm plugins current, with snapshot, verification and rollback; ship both in one signed
release.

**Architecture:** `pve-update.sh` stays one file (self-update ships one file + `.sig`). The Homebridge decision logic is a Node
script embedded as `HB_PROBE` (run inside the CT with the apt package's own Node and npm's bundled `semver`), tested on the Mac
with `node --test`. Everything else is bash in `scan_ct`/`act_ct`, tested by `tests/run-tests.sh` against the fake `pct`.

**Tech Stack:** bash 5 (runs as root on the PVE host), POSIX sh + Node ≥22 inside the CT, `node:test` (Mac, Node 26),
shellcheck.

**Specs:** `docs/superpowers/specs/2026-11-29-remove-community-scripts-design.md`,
`docs/superpowers/specs/2026-11-29-homebridge-npm-updates-design.md`

## Global Constraints

- Repo: `/Users/seanwilliams/Developer/Homelab-Improvements/pve-updater` (own git repo, branch `main`, remote GitHub
  `H0tChicken/pve-updater`). Commit after every task; **no push until Task 6 asks the user**.
- macOS bash 3.2 can't run the script or `tests/run-tests.sh`: run them on prox:
  `rsync -a --delete ./ prox:/tmp/pve-updater-test/ && ssh prox 'cd /tmp/pve-updater-test && bash tests/run-tests.sh'`
  (fakes only; nothing real is touched — see the header of `tests/run-tests.sh`). Node tests run on the Mac.
- `shellcheck pve-update.sh tests/run-tests.sh tests/fakes/pct` clean (existing disables kept) at the end of every task.
- Card/board style: existing helpers and colours (`C_*`, `ts`, `✔ ▲ ⊘ ⚠ ✖`), "Bridge Console" wording style.
- Nothing from a CT is ever `eval`ed; values pass as positional args (`sh -c '…' _ "$x"`) like the existing code.
- Homebridge layout (official apt package): storage `/var/lib/homebridge`, Node/npm `/opt/homebridge/bin/{node,npm}`, semver
  `/opt/homebridge/lib/node_modules/npm/node_modules/semver`, log `/var/lib/homebridge/homebridge.log`, service `homebridge`.
- Snapshot names: Docker `<ds>@pve-update-<RUN_ID>-docker` (unchanged), Homebridge `<ds>@pve-update-<RUN_ID>-homebridge`.
- Only npm dist-tag `latest`. Never install a Homebridge core major. Never touch a dependency whose spec isn't a semver range.

## Review Focus

1. hb-service truncating/rotating `homebridge.log` on restart — verification must key on the **last** `Started Homebridge v`
   line and its text differing from the pre-restart one, never on line offsets (Task 5 test "stale start line").
2. Scoped plugin names (`@scope/name@1.2.3`) — splitting `name@ver` must use the **last** `@` (Tasks 4/5 tests use
   `@homebridge-plugins/homebridge-lutron`).
3. npm registry slow or down — each `npm view` bounded (30 s), the whole probe bounded (`timeout 180`), result = NOT CHECKED
   with nothing queued (Task 3 test "npm fails", Task 4 test "probe didn't finish").
4. CT with the `homebridge` apt package but no `/var/lib/homebridge/node_modules/homebridge` (other layout, fresh install) — no
   HB section, no error (Task 4 test "#none").
5. A CT that still has `/usr/bin/update` — warned on card + board in check **and** apply mode, never executed (Task 2 tests).

---

### Task 1: Test harness ready for the trim

Make the fake CT default to "no community script" and move the signal tests off the community script, while the current code
still passes everything.

**Files:**
- Modify: `tests/fakes/pct` (header comment + `cat /usr/bin/update` + `apt-get upgrade -y` branches)
- Modify: `tests/run-tests.sh` (`run_signal`, scenarios 1–28)

**Interfaces:**
- Produces (fake state files): `cs` (exists → CT has `/usr/bin/update`; replaces `no_cs`), `apt_wait` (exists → the fake
  `apt-get upgrade -y` touches `step_started`, waits ≤30 s for `step_go`). `run_signal <SIG>` waits on `step_started`, touches
  `step_go`.

- [ ] **Step 1:** In `tests/fakes/pct`: `cat /usr/bin/update` exits 1 unless `$S/cs` exists; delete `no_cs`; the
  `apt-get upgrade -y` branch honours `apt_wait` like `cs_wait` does today. Update the header comment.
- [ ] **Step 2:** In `tests/run-tests.sh`: add `touch "$S/cs"` to every scenario that relies on the community script
  (1–7, 10, 11, 14, 15, 17–20), drop every `no_cs` touch; `run_signal` uses `step_started`/`step_go`.
- [ ] **Step 3:** Rewrite 19 and 20 on apt (no `cs`): 19 = `apt_pending apt_fail apt_wait`, `run_signal INT` → exit 130,
  `HOLDING — WAITING FOR 1 CT`, `AFTER ACTION — INTERRUPTED`, board `✖ $CT \(profilarr\): apt upgrade failed \(exit 3\)`, push
  `Priority: 4`. 20 = `apt_pending apt_wait`, `run_signal TERM` → exit 143, `APPLIED — apt upgrades`, `INTERRUPTED`, no push.
- [ ] **Step 4:** Run the suite on prox. Expected: `failed: 0` (the old CS-based 19/20 are gone, so the count changes).
- [ ] **Step 5:** shellcheck, then commit `tests: fake CT defaults to no community script; signal tests on apt`.

### Task 2: Remove community-script support, keep a warning

**Files:**
- Modify: `pve-update.sh` — header comment (steps list ~L40–50), `C_CS` (~L114), `TOTAL_COMMUNITY` (~L501), `major_ahead`
  (~L606–613), `cs_recover` (~L667–767, delete), `ARR_PROBE` (~L908–957), `emit_result`/`save_state` (~L962–987), `scan_ct`
  steps 2–3 (~L1102–1261), `finish_scan` (~L1414–1422), `act_ct` (deferral/stopped resets ~L1474/1487, step 3 ~L1534–1659),
  `tally_results` (~L1875–1900), `print_summary` (CS counter ~L1984, skip comment ~L2001)
- Modify: `tests/run-tests.sh`, `tests/fakes/pct` (`bash /tmp/.pve_update_` branch becomes a tripwire), `README.md`

**Interfaces:**
- Consumes: Task 1 fakes (`cs`).
- Produces: `ARR_PROBE` line format `app|running|branch|mechanism|UpdateAutomatically|offered,...|note` (no marker/started,
  no `ARR_ONLY`); results line loses the `ct_community` column (13 fields); `cs_slug` is still parsed (existing
  `SCRIPT_SLUG`/`/ct/<slug>.sh` code) only for the warning; `C_RBK` and `list_minus`/`ct_running_services` stay (Task 5).
  Commit hash of this task = `$TRIM` (Task 5 restores `cs_recover` from `$TRIM^`).

- [ ] **Step 1: Write the failing tests** (append; renumber freely):
  - "community script found: warned, listed, never run" — `touch "$S/cs"`; `run` → exit 0; out has
    `COMMUNITY SCRIPT FOUND — not run`; out has `SKIPPED — NEEDS ACTION` and
    `$CT \(profilarr\): community script \(profilarr\) found, not run — update by hand`; calls.log hasnt
    `bash /tmp/\.pve_update_`; hasnt `^zfs `; no push.
  - same in check mode — `run --no-update-check "$CT"` → card line present, exit 0.
  - "community script + apt pending: apt applies, script never runs" — `cs apt_pending` → `apt-get upgrade -y` in calls,
    no `bash /tmp/\.pve_update_`, no `^zfs `.
  - "*arr report paths" — `arr` = `radarr|7.0.1|develop|builtin|True|7.0.1||` → out has `updates itself`; second run with
    `False` → `No automatic update path`; neither mentions `community script`.
- [ ] **Step 2:** Run on prox → the new tests FAIL (script still runs the community script).
- [ ] **Step 3: Implement.** Delete everything listed in the spec's "What goes". Check step: when `cat /usr/bin/update`
  succeeds, print `${C_IND}`-style line `⚠ COMMUNITY SCRIPT FOUND — not run; update <slug|this app> by hand or move it off
  community scripts` and set `ct_skipped="community script (<slug>) found, not run — update by hand"` (both modes). Nothing
  of it reaches `act_ct`. *arr path line: builtin+True → `updates itself`; package mechanism unchanged; else the existing
  "No automatic update path" lines. `finish_scan`: `ct_todo=1` only for `ct_pkg`/`docker_todo`. Board: drop the `CS N
  community-script CTs` item; skip-list comment no longer mentions community scripts.
- [ ] **Step 4:** Delete scenarios that exist only for community scripts (old 1–6, 14, 15, 17, 18); 7 uses `apt_pending
  apt_fail` for its push; 9–11 keep `cat /usr/bin/update` as the "was checked" marker; 10/11 use `apt_pending` and assert
  `apt-get upgrade -y` / its absence instead of `bash /tmp/.pve_update_`; remove `cs_mode`, `cs_slug`, `cs_wait`, `logdir`
  if unused. Fake: `bash /tmp/.pve_update_` and `cat > /tmp/.pve_update_` fall to `unhandled`.
- [ ] **Step 5:** README: remove the community-script feature bullet, guard, low-disk, rollback paragraphs, community parts
  of the P4/P5 table and `--apt-only` comment; describe the warning in one bullet; tests paragraph no longer mentions the
  community-script rollback. Header comment: steps 0–2 + "3. Docker"; one line for the warning.
- [ ] **Step 6:** Suite on prox → `failed: 0`; `grep -niE 'community|cs_' pve-update.sh` → only the warning code + its
  comment.
- [ ] **Step 7:** shellcheck; commit `Remove community-script support; warn when one is found`. Record the hash as `$TRIM`.

### Task 3: `HB_PROBE` — the Homebridge decision script

**Files:**
- Modify: `pve-update.sh` (new block after `ARR_PROBE`: `HB_PROBE=$(cat <<'JS'` … `JS` `)`)
- Create: `tests/hb-probe.test.mjs`, `tests/fakes-hb/npm` (executable `#!/usr/bin/env node`)

**Interfaces:**
- Produces: `HB_PROBE` (Node source, run as `node -e "$HB_PROBE"`). Env: `HB_DIR` (default `/var/lib/homebridge`),
  `HB_NPM` (default `/opt/homebridge/bin/npm`), `HB_SEMVER` (default
  `/opt/homebridge/lib/node_modules/npm/node_modules/semver`), `HB_NODE_VERSION` (default `process.version`). Output, one
  line per `dependencies` entry, core first, then `#done`:
  `pkg|<name>|<installed>|<latest>|<action>|<reason>` with action ∈ `update | current | held | local | unknown`.
- Rules: spec where `semver.validRange(spec)` is null → `local` (`reason`: `installed from <file|git|url|tag> — not updated`),
  npm never called for it. Installed = `node_modules/<name>/package.json` version; missing → `unknown`, `not installed`.
  Latest = `execFileSync(HB_NPM, ['view', name+'@latest', 'version', 'engines', '--json'], {timeout: 30000})`; failure →
  `unknown`, `registry didn't answer`. Core (`homebridge`): newer major → `held`, `new major <v> — update Homebridge by hand`;
  newer → `update`. Core target = latest if `update`, else installed. Plugin newer **major** → `update` only if new
  `engines.homebridge` (if set) is satisfied by the core target and `engines.node` (if set) by `HB_NODE_VERSION`; else `held`,
  `<v> needs Homebridge <range>` / `<v> needs Node <range>`. Plugin newer minor/patch → `update` (no engines check). Not newer
  → `current`.
- Fake npm: reads `HB_FAKE_REGISTRY` (JSON `{ "<name>": {"version": "...", "engines": {...}} | "fail" }`), appends argv to
  `HB_FAKE_CALLS`, prints the npm-style JSON or exits 1.

- [ ] **Step 1: Write the failing tests** in `tests/hb-probe.test.mjs` (`node:test`; extract the probe source from
  `pve-update.sh` between `HB_PROBE=$(cat <<'JS'` and `^JS$`; build a temp `HB_DIR` per test; `HB_SEMVER` =
  `$(npm root -g)/npm/node_modules/semver`; `HB_NODE_VERSION=v26.13.1`). Cases, asserting the exact `pkg|…` line:
  1. core 2.5.0 → 2.5.1: `pkg|homebridge|2.5.0|2.5.1|update|`
  2. core 2.5.1 → 3.0.0: `held`, reason `new major 3.0.0 — update Homebridge by hand`; a plugin with
     `engines.homebridge ^3.0.0` major is then `held`, `… needs Homebridge ^3.0.0`
  3. plugin minor whose engines would fail → still `update`
  4. plugin major, engines satisfied → `update`
  5. plugin major needs `^2.6.0`, core going 2.5.1 → 2.6.0 in the same run → `update`
  6. plugin major needs Node `^24` (node v26.13.1) → `held`, `needs Node ^24`
  7. `file:local-plugins/x.tgz` → `local`; fake npm calls never mention it
  8. `git+https://…`, `user/repo`, `latest` → `local`
  9. registry `"fail"` for one plugin → that one `unknown`, `registry didn't answer`; the others still decided
  10. dependency without `node_modules/<name>` → `unknown`, `not installed`
  11. scoped `@homebridge-plugins/homebridge-lutron` 3.2.3 → 3.2.4 → `update`
  12. up to date → `current`; output ends with `#done`
- [ ] **Step 2:** `node --test tests/hb-probe.test.mjs` → FAIL (`HB_PROBE` not found).
- [ ] **Step 3:** Implement `HB_PROBE` (plain CommonJS, no dependencies beyond `require(HB_SEMVER)`, `fs`, `path`,
  `child_process`; never prints secrets; `|` in a reason replaced).
- [ ] **Step 4:** `node --test tests/hb-probe.test.mjs` → all pass. Suite on prox still `failed: 0`.
- [ ] **Step 5:** shellcheck; commit `Homebridge: decision probe (HB_PROBE) + node tests`.

### Task 4: Homebridge check step

**Files:**
- Modify: `pve-update.sh` — `C_HB` colour next to `C_DKR`; `scan_ct` new section "5. HOMEBRIDGE" after Docker; `save_state`;
  `finish_scan`; header comment; `tests/fakes/pct`; `tests/run-tests.sh`

**Interfaces:**
- Consumes: `HB_PROBE` (Task 3), `has_homebridge` (existing `dpkg -s homebridge` probe).
- Produces (saved state for Task 5): `hb_todo` (array of `<name>@<ver>`), `hb_owner`, `hb_home`, `hb_core` (expected core
  version after the apply), `hb_expect` (array `<name>|<ver>` for every plugin with an installed version: target if `update`,
  else installed).
- In-CT command contract (the fake matches on `#owner|`): `timeout 180 pct exec <ct> -- sh -c '<wrapper>' _ "$HB_PROBE"`;
  wrapper prints `#none` if `/var/lib/homebridge/package.json` or `node_modules/homebridge` is missing, else
  `#owner|<user>|<home>` (`stat -c %U`, `getent passwd`) then `exec /opt/homebridge/bin/node -e "$1"`.
- Fake state: `hb` (exists → `dpkg -s homebridge` says yes), `hb_probe` (file printed for the probe; default
  `#owner|homebridge|/home/homebridge` + `pkg|homebridge|2.5.1|2.5.1|current|` + `#done`), `hb_probe_exit` (exit code to
  return instead, e.g. 124).

- [ ] **Step 1: Write the failing tests:**
  - "homebridge check: pending, held and local shown; held is a skip; check mode installs nothing" — `hb`, probe lines: core
    `update` 2.5.0→2.5.1, lutron (scoped) `update` 3.2.3→3.2.4, a plugin `held`, hubspace `local`; `run --no-update-check
    "$CT"` → out has `homebridge 2.5.0 ━▶ 2.5.1`, `▲ PENDING`, `⊘ HELD — `, `LOCAL BUILD — not updated`,
    `SKIPPED — NEEDS ACTION` entry naming the held plugin; calls.log hasnt `npm install`.
  - "#none layout: no HB section" — probe prints `#none` → out hasnt `HOMEBRIDGE`; exit 0.
  - "probe didn't finish: NOT CHECKED, nothing to apply" — `hb_probe_exit` 124 → out has `NOT CHECKED`, `NOTHING TO APPLY`.
  - "--apt-only: no Homebridge probe" — calls.log hasnt `#owner|`.
- [ ] **Step 2:** Suite on prox → new tests FAIL.
- [ ] **Step 3:** Implement the section (header `$(ts) CHECKING HOMEBRIDGE`; per line: `current` → `✔ CURRENT`, `update` →
  `▲ PENDING` (+ "updated in the apply step" / "run with --apply"), `held` → `⊘ HELD — <reason>` and append
  `homebridge: <name> <latest> held (<reason>)` to `ct_skipped`, `local` → `· LOCAL BUILD — not updated`, `unknown` →
  `⚠ NOT CHECKED — <reason>`; missing `#done` or non-zero exit → `⚠ NOT CHECKED — Homebridge check didn't finish`, nothing
  queued). `finish_scan`: `ct_todo=1` when `hb_todo` is non-empty. Add the four vars to `save_state`.
- [ ] **Step 4:** Suite on prox → `failed: 0`.
- [ ] **Step 5:** shellcheck; commit `Homebridge: check step`.

### Task 5: Homebridge apply step with verification and rollback

**Files:**
- Modify: `pve-update.sh` — `docker_snapshot` → generic `rootfs_snapshot`; new `ct_rollback` (restored from
  `git show $TRIM^:pve-update.sh`, function `cs_recover`, generalised); new `hb_state`; `act_ct` new step "5. HOMEBRIDGE"
  after the Docker prune; README; `tests/fakes/pct`; `tests/run-tests.sh`

**Interfaces:**
- Consumes: Task 4 state vars; `ct_rootfs_dataset`, `ct_running_services`, `list_minus`, `add_fail_note`, `C_SNAP`, `C_RBK`.
- Produces:
  - `rootfs_snapshot <ctid> <suffix> <purpose>` → sets `step_snap` (empty if none), prints `TAKEN … (kept until the next
    <purpose> here)` / `NO SNAPSHOT — …`, destroys older `@pve-update-<YYYYMMDD-HHMMSS>-<suffix>` snapshots of that dataset.
    Docker calls it with `docker "container update"` (existing tests 24–28 must pass unchanged).
  - `ct_rollback <snap> <what> <dir> <before> <t0>` — from `cs_recover` minus community-specific evidence/wording: writes
    `ct-journal.txt`, `kernel.txt`, `services.txt`, `summary.txt` into `<dir>`, stop → `zfs rollback -r` → start (only if it
    was running) → wait ≤60 s for `<before>` services → same outcome labels/priorities as `cs_recover` (4 recovered; 5 left
    stopped / not recovered / rollback failed with snapshot kept / CT down); note = `<what>; <outcome>; log: <dir>`; destroys
    `<snap>` after a successful rollback.
  - `hb_state <ctid>` → prints `active=<state>` then the ANSI-stripped log from the **last** line containing
    `Started Homebridge v` to the end (one `pct exec`; command contains `Started Homebridge v` — the fake matches on that).
- Apply sequence: `rootfs_snapshot "$ctid" homebridge "Homebridge update"`; `t0`, `before`; `prev=$(hb_state)` start line;
  `timeout 300 pct exec <ct> -- runuser -u "$hb_owner" -- env HOME="$hb_home" PATH=/opt/homebridge/bin:/usr/bin:/bin sh -c
  'cd /var/lib/homebridge && npm install --omit=dev --save "$@"' _ "${hb_todo[@]}"` (output tee'd to a temp log, indented
  into the card); on success `pct exec <ct> -- systemctl restart homebridge`; poll `hb_state` every 5 s for ≤120 s until:
  `active=active`, the start line differs from `prev` and contains `Started Homebridge v${hb_core} `, every `hb_expect`
  entry has `Loaded plugin: <name>@<ver>`, no `ERROR LOADING PLUGIN`, and count(`Initializing child bridge`) ==
  count(`Child bridge started successfully`). Success → `✔ UPDATED — <list>`, snapshot kept. Failure (npm exit ≠ 0,
  restart fails, or deadline) → evidence dir `${PVE_UPDATE_LOG_DIR}/${RUN_ID}-ct${ctid}-homebridge/` with `npm.log` and
  `homebridge-after.log` (last `hb_state`), `ct_error=true`, `ct_rollback "$step_snap" "<what>" …` where `<what>` =
  `homebridge update failed (npm exit N)` | `homebridge didn't restart` | `homebridge check failed after the update: <first
  failed condition>`.
- Fake state: `hb_npm` (`ok` default | `fail` → prints `npm error code ENOENT`, exit 254); `hb_log_before`, `hb_log_after`
  (printed by the `Started Homebridge v` exec before/after `hb_restarted` exists); `systemctl restart homebridge` touches
  `hb_restarted` (`hb_restart_fail` → exit 1); `hb_active` (default `active`). `fs/enabled`/`running` gain
  `homebridge.service` in these scenarios so `ct_rollback`'s service wait has something to check.

- [ ] **Step 1: Write the failing tests** (Homebridge scenarios set `hb`, a probe with core 2.5.0→2.5.1 and scoped lutron
  3.2.3→3.2.4 queued, `hb_log_before` = start line `v2.5.0` + plugins, `hb_log_after` = start line `v2.5.1`, `Loaded plugin:
  @homebridge-plugins/homebridge-lutron@3.2.4`, 1× init + 1× started child bridge):
  1. success — exit 0; `zfs snapshot …@pve-update-[0-9]{8}-[0-9]{6}-homebridge$` before `npm install`; npm argv contains
     `homebridge@2.5.1 @homebridge-plugins/homebridge-lutron@3.2.4`; restart called; `UPDATED`; snapshot kept; no push; with
     `apt_pending` too, `apt-get upgrade -y` comes before `npm install` in calls.log.
  2. npm fails — exit 1; no restart; `zfs rollback -r …-homebridge`; CT running; `homebridge.service` running; snapshot
     destroyed; log dir has `npm.log` containing `ENOENT`; push `Priority: 4`, body has `homebridge update failed (npm exit 254)`.
  3. plugin load error — `hb_log_after` has `ERROR LOADING PLUGIN @homebridge-plugins/homebridge-lutron:` → rollback, P4,
     body names `ERROR LOADING PLUGIN`.
  4. child bridge missing — 2 inits, 1 started → rollback, P4.
  5. stale start line — `hb_log_after` = `hb_log_before` → rollback after the deadline (fake `sleep` is instant), P4.
  6. restart fails — `hb_restart_fail` → rollback, P4, `homebridge didn't restart`.
  7. root disk not on ZFS + npm fails — `NO SNAPSHOT`, no rollback, P4 or P5 per `ct_rollback`'s no-snapshot rule.
  8. won't stop (`fail_stop`) + npm fails — no rollback, snapshot kept, P5, `snapshot kept`.
  9. rolled back but won't start (`fail_start`) — P5, `didn't start`.
  10. earlier `…-20261101-010101-homebridge` snapshot replaced; an unrelated `@manual-keep` kept.
- [ ] **Step 2:** Suite on prox → new tests FAIL; Docker tests 24–28 still pass.
- [ ] **Step 3:** Generalise `docker_snapshot` → `rootfs_snapshot`; restore + generalise `ct_rollback`; implement `hb_state`
  and the apply step.
- [ ] **Step 4:** Suite on prox → `failed: 0`; `node --test tests/hb-probe.test.mjs` passes.
- [ ] **Step 5:** README: a "Homebridge" bullet (what's checked, `latest` only, core majors held, plugin majors by engines,
  local builds skipped, snapshot kept until the next Homebridge update, verification conditions, rollback + P4/P5), P4/P5
  table rows, tests paragraph (fake Homebridge CT + `node --test tests/hb-probe.test.mjs` on any machine with Node ≥22).
- [ ] **Step 6:** shellcheck; commit `Homebridge: apply step with verification and rollback`.

### Task 6: Live check, release, lab runbook

**Files:**
- Modify: `pve-update.sh.sig` (pve-updater); `CLAUDE.md`, `ARCHITECTURE.md` (Homelab repo, `..`)

- [ ] **Step 1:** Read-only live check: `scp pve-update.sh prox:/tmp/pve-update-test.sh && ssh prox 'bash
  /tmp/pve-update-test.sh --no-update-check 101'`. Expected: HB section lists homebridge 2.5.1 `CURRENT` (or a real pending
  update), lutron/homeconnect, `@xenuiswatching/homebridge-hubspace` `LOCAL BUILD — not updated`; no community-script
  warning; no `unhandled`/bash errors. Then a full check `ssh prox 'bash /tmp/pve-update-test.sh --no-update-check'` → every CT
  card renders, board has no `CS` item. `rm /tmp/pve-update-test.sh` on prox.
- [ ] **Step 2:** `./sign-release.sh` (bare, no `SIGN_KEY`); commit `pve-update.sh.sig` with message `Sign release: remove
  community scripts, Homebridge core + plugin updates`.
- [ ] **Step 3:** **Ask the user** before pushing and self-updating pve. On yes: `git push origin main`;
  `ssh prox '/root/pve-update.sh --self-update -y'`; compare `ssh prox sha256sum /root/pve-update.sh` with local
  `shasum -a 256 pve-update.sh`.
- [ ] **Step 4:** Homelab runbook (`../CLAUDE.md` pve-update paragraph + Follow-ups "pve-updater", `../ARCHITECTURE.md`
  pve-update section; re-read before editing — other sessions edit them): installed commit + sha256; community-script
  support removed (warning only); Homebridge step (snapshot `-homebridge`, evidence dir, rollback); drop "Known gap: community
  scripts get `yes`", "300 s community-script timeout"; CT 101 row: Homebridge core + plugins now updated by `pve-update
  --apply`, Hubspace local build skipped. Commit in the Homelab repo.
- [ ] **Step 5:** Ask the user whether to close GitHub issue #4 (moot after the trim) — outward-facing, don't do it unasked.
- [ ] **Step 6:** Tell the user the first real `--apply` is theirs to run (manual-only), and what to look for (HB section,
  `-homebridge` snapshot via `zfs list -t snapshot | grep -- -homebridge`).
