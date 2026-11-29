# Homebridge core + plugin updates — design

Date: 2026-11-29 · Status: approved 2026-11-29

## Intent

`--apply` should keep Homebridge and its plugins current so the user never has to remember the Homebridge UI's update
buttons. Today pve-update upgrades only the `homebridge` apt package (Node runtime + UI). Homebridge core and every plugin are
npm dependencies in the storage dir (`/var/lib/homebridge/package.json`) that only the UI updates.

## Goals

- Check step reports, per CT: Homebridge core and each plugin, installed → latest, and what the apply will do with it.
- Apply step installs the queued updates, restarts Homebridge, verifies it came back, and rolls the CT back on failure.
- Auto-detected like everything else: no config, no CT IDs. (Personal tool since 2026-11-29: the apt-package layout is the
  only one that matters.)

## Non-goals

- Node runtime and Homebridge UI (`homebridge-config-ui-x`): the apt package owns them; unchanged.
- Beta/alpha dist-tags: `latest` only.
- Homebridge in Docker (the Docker step covers it) or installs not made with the official apt package (global npm, hb-service on
  other layouts): not detected, not touched.
- Unattended runs (the tool is run by hand).

## Anti-goals (a failure even if it "works")

- Touching a dependency installed from a file, tarball, git, URL or link (local/forked builds): it must be skipped, never
  "updated" to the registry release.
- Installing a Homebridge **core** major (e.g. 2.x → 3.x) unattended.
- Leaving Homebridge down after a failed update without a rollback attempt and a push.

## Approaches considered

- **A. npm in the storage dir, the same command the UI runs** (`npm install --omit=dev --save <pkg>@<ver>`, seen in the UI's
  log). **Chosen:** no credentials, portable, identical to the UI path.
- B. Homebridge UI REST/websocket API: needs UI credentials stored on the host (a new secret). Rejected.
- C. `hb-service` CLI: no clearly supported core-update command; same npm underneath. Rejected.

## Decided (user)

- Approach A; core and plugins both updated.
- Core majors: never installed; reported as held.
- Plugin majors: installed when the new version's `engines.homebridge` is satisfied by the core version that will be running
  after this apply and `engines.node` by the CT's Node; otherwise held and reported with the reason. A plugin that breaks at
  runtime is caught by the post-restart check and rolled back.

## Design

**Detection (check step, after the existing steps; skipped with `--apt-only`):** apt CT where `dpkg -s homebridge` succeeds
(already probed for `UPDATE_HOMEBRIDGE_FORCE`) and `/var/lib/homebridge/package.json` + `node_modules/homebridge` exist. Use
the package's own runtime `/opt/homebridge/bin/{node,npm}`, run as the owner of `/var/lib/homebridge` with that user's HOME.

**Check:** for each `dependencies` entry: skip non-registry specs (`file:`, `link:`, `git…`, `http(s):`, `user/repo`) with a
"local build — not updated" line. Installed version from `node_modules/<pkg>/package.json`; latest from
`npm view <pkg>@latest version engines --json` (read-only). Core decided first (major ahead → held), then plugins against the
resulting core version. Registry unreachable → NOT CHECKED, nothing queued for that package. Output: a new section in the
card in the existing style (`name installed ━▶ latest`, `✔`, `▲ PENDING`, `⊘ HELD — reason`). The queue (`pkg@ver …`) and the
storage owner go into the saved state; anything queued sets `ct_todo=1`.

**Apply (in act_ct, after apt, community script and Docker):**
1. ZFS snapshot of the root disk `<ds>@pve-update-<run>-homebridge` (no ZFS subvol → proceed without, say so, like the other
   steps). Kept until the next run that updates Homebridge, like the `-docker` snapshot.
2. One `npm install --omit=dev --save <queue>` as the storage owner, with a timeout.
3. `systemctl restart homebridge`; wait (bounded) until, after the restart time, the service is active, the log shows
   `Started Homebridge v<expected core>`, every plugin logged `Loaded plugin: <pkg>@<expected ver>`, no plugin load error,
   and every `Initializing child bridge` has its `Child bridge started successfully`.
4. Any failure in 2–3 → evidence dir under `PVE_UPDATE_LOG_DIR` (npm debug log, homebridge.log tail, journal), stop CT →
   `zfs rollback -r` → start → check Homebridge is active again → FAULT with priority by outcome (4 recovered, 5 not).
   The rollback machinery comes back from the removed `cs_recover` (git history, see
   `2026-11-29-remove-community-scripts-design.md`), generalised into a `ct_rollback` helper this step calls.

**Depends on:** the community-script removal lands first; both ship in one signed release.

**Tests:** extend `tests/run-tests.sh`/fakes with a fake Homebridge CT: up to date; core patch + plugin update applied;
core major held; incompatible plugin major held; `file:` dependency skipped; npm failure → rollback; restart/verify failure
→ rollback; no ZFS → no snapshot, no rollback, FAULT.

## Left to the builder

Exact log strings (verify against a real Homebridge 2.5 log), semver matching (use the `semver` module already in the install;
if missing, hold majors), timeouts, card wording, whether new result counters are needed or the `ct_app_*` ones are reused,
README section.
