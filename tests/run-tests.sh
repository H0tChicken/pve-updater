#!/usr/bin/env bash
# shellcheck disable=SC2016  # file-wide: single-quoted $ patterns are literal on purpose
# =============================================================================
# tests/run-tests.sh — scenario tests for the apply step and its rollback path
# =============================================================================
# Runs pve-update.sh --apply against one fake CT (and, in some scenarios, a
# second idle one). pct, zfs, pvesm, curl and
# journalctl are test doubles (tests/fakes/), and PATH holds only those plus
# /usr/bin:/bin, so the real pct/zfs/pvesm in /usr/sbin can't be reached and
# apt-get/systemctl/qm are tripwires. Nothing on the host or in any real CT is
# touched. Needs root (the script checks EUID) and bash 4+, so run it on the
# PVE host or any Linux box:  sudo bash tests/run-tests.sh
# =============================================================================
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../pve-update.sh"
FAKES="$HERE/fakes"
CT=9104
PASS=0 FAIL=0
FAILED_NAMES=()

# A fresh fake CT. Profilarr and cron run; no community script unless the
# scenario sets cs; the rootfs is a ZFS subvol unless the scenario says otherwise.
setup() {
  S=$(mktemp -d)
  echo running > "$S/status"
  echo "VM-Pool:subvol-$CT-disk-0" > "$S/rootfs"
  echo "/VM-Pool/subvol-$CT-disk-0" > "$S/pvesm_path"
  echo "/VM-Pool/subvol-$CT-disk-0" > "$S/zfs_path"
  echo "VM-Pool/subvol-$CT-disk-0" > "$S/zfs_ds"
  mkdir -p "$S/fs" "$S/logs" "$S/hooks"
  printf 'cron.service\nprofilarr.service\n' > "$S/fs/enabled"
  : > "$S/fs/broken"
  cp "$S/fs/enabled" "$S/running"
  : > "$S/snapshots"; : > "$S/calls.log"
  printf 'PVE_UPDATE_NTFY=https://ntfy.example/homelab-updates\nPVE_UPDATE_NTFY_TOKEN=tk_secret123\n' > "$S/config"
}

# Run the script, by default '--apply -y --no-update-check <CT>' (stdin is
# never a terminal here, so --apply needs -y). Other arguments replace those.
# Output in $S/out, exit code in $RC. FAKE_CT2 (if set) adds the idle CT.
run() {
  local args=("$@")
  [[ ${#args[@]} -gt 0 ]] || args=(--apply -y --no-update-check "$CT")
  env -i HOME=/root PATH="$FAKES:/usr/bin:/bin" FAKE_STATE="$S" FAKE_CT="$CT" \
    FAKE_CT2="${FAKE_CT2:-}" PVE_UPDATE_CONFIG="$S/config" PVE_UPDATE_LOG_DIR="$S/logs" \
    PVE_UPDATE_HOOK_DIR="$S/hooks" \
    bash "$SCRIPT" "${args[@]}" </dev/null > "$S/out" 2>&1
  RC=$?
}

# Run the default apply in the background, wait until the fake apt upgrade
# is running (the scenario sets apt_wait), send signal $1 to the script, then
# let the upgrade finish. Output in $S/out, exit code in $RC. A script's
# background jobs start with SIGINT ignored, and an ignored signal can't be
# trapped, so perl puts the default back before it runs pve-update.sh.
run_signal() {
  local pid i
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
    env -i HOME=/root PATH="$FAKES:/usr/bin:/bin" FAKE_STATE="$S" FAKE_CT="$CT" \
    PVE_UPDATE_CONFIG="$S/config" PVE_UPDATE_LOG_DIR="$S/logs" PVE_UPDATE_HOOK_DIR="$S/hooks" \
    bash "$SCRIPT" --apply -y --no-update-check "$CT" </dev/null > "$S/out" 2>&1 &
  pid=$!
  i=0
  while [[ ! -e "$S/step_started" ]] && (( i++ < 300 )); do /usr/bin/sleep 0.1; done
  kill -s "$1" "$pid"
  /usr/bin/sleep 0.5      # the script is now waiting on its job
  touch "$S/step_go"
  wait "$pid"; RC=$?
}

# A busy hook for CT $1 that records its call and exits $2.
hook() {
  # shellcheck disable=SC2016  # $1 is the hook's own argument
  printf '#!/bin/sh\necho "hook $1" >> "%s/calls.log"\nexit %s\n' "$S" "$2" > "$S/hooks/$1"
  chmod +x "$S/hooks/$1"
}

_t=""
check() {  # check "<what>" <command...>
  local what="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); FAILED_NAMES+=("$_t: $what")
    echo "    ✘ $what"
  fi
}
has()     { grep -qE -- "$2" "$1" 2>/dev/null; }
hasnt()   { ! grep -qE -- "$2" "$1" 2>/dev/null; }
exists()  { [[ -e "$1" ]]; }
missing() { [[ ! -e "$1" ]]; }
equals()  { [[ "$1" == "$2" ]]; }
empty()   { [[ ! -s "$1" ]]; }

begin() { _t="$1"; echo "• $1"; setup; }
end() {
  check "no unmodelled calls" missing "$S/unhandled"
  [[ -f "$S/unhandled" ]] && sed 's/^/      /' "$S/unhandled"
  if [[ $FAIL -gt 0 && -n "${KEEP:-}" ]]; then echo "    state kept in $S"; else rm -rf "$S"; fi
}

# --- 7. Config is parsed, never executed -------------------------------------
begin "config file values are read as data, not run"
touch "$S/apt_pending" "$S/apt_fail"
printf 'PVE_UPDATE_NTFY=$(touch %s/pwned)\nPVE_UPDATE_NTFY_TOKEN="tk_quoted"\n' "$S" > "$S/config"
run
check "command substitution not run" missing "$S/pwned"
check "quotes stripped from token"  has "$S/curl.stdin" "Bearer tk_quoted\"$"
end

# --- 8. No terminal and no -y: refused before anything runs -----------------
begin "--apply without a terminal or -y refuses before touching anything"
run --apply --no-update-check "$CT"
check "exit 1"                      equals "$RC" 1
check "says why"                    has "$S/out" "no terminal to confirm on"
check "no pct call at all"          hasnt "$S/calls.log" "^pct "
check "no zfs call"                 hasnt "$S/calls.log" "^zfs "
end

# --- 9. Nothing to apply: the check runs, the apply step never does ----------
begin "nothing to apply: exits after the check without acting"
hook "$CT" 0
run
check "exit 0"                      equals "$RC" 0
check "says so"                     has "$S/out" "NOTHING TO APPLY"
check "the CT was checked"          has "$S/calls.log" "^pct exec $CT -- cat /usr/bin/update"
check "hook not called"             hasnt "$S/calls.log" "^hook "
check "no snapshot"                 hasnt "$S/calls.log" "^zfs snapshot"
check "no apply step"               hasnt "$S/out" "EXECUTING UPDATE SEQUENCE"
end

# --- 10. A CT the check found nothing in is left alone by the apply ----------
begin "an idle CT is checked but never touched by the apply step"
touch "$S/apt_pending"
FAKE_CT2=9105; hook "$CT" 0; hook 9105 0
run --apply -y --no-update-check "$CT" 9105
check "exit 0"                      equals "$RC" 0
check "idle CT was checked"         has "$S/calls.log" "^pct exec 9105 -- cat /usr/bin/update"
check "busy CT was updated"         has "$S/calls.log" "apt-get upgrade -y"
check "busy CT's hook ran"          has "$S/calls.log" "^hook $CT$"
check "idle CT's hook never ran"    hasnt "$S/calls.log" "^hook 9105$"
check "idle CT never snapshotted"   hasnt "$S/calls.log" "^zfs snapshot .*9105"
check "no apply card for it"        hasnt "$S/out" "DECK 9105\]─\[IDLE\]─\[EXECUTE"
FAKE_CT2=""
end

# --- 11. Hook defers the CT after the check ----------------------------------
begin "hook deferral: checked first, then deferred untouched, no push"
touch "$S/apt_pending"
hook "$CT" 1
run
check "exit 0"                      equals "$RC" 0
check "checked before the hook"     equals "$(grep -nE '^(pct exec '"$CT"' -- cat /usr/bin/update|hook '"$CT"')$' "$S/calls.log" | cut -d: -f2- | paste -sd'|' -)" "pct exec $CT -- cat /usr/bin/update|hook $CT"
check "shows DEFERRED"              has "$S/out" "DEFERRED"
check "no snapshot"                 hasnt "$S/calls.log" "^zfs snapshot"
check "apt not run"                 hasnt "$S/calls.log" "apt-get upgrade -y"
check "listed as a skip"            has "$S/out" "deferred by hook \(exit 1\)"
check "no push"                     missing "$S/curl.args"
end

# --- 12. apt upgrade fails: FAULT with apt's exit code, exit 1, P4 push ------
begin "failed apt upgrade: FAULT with its exit code, exit 1, P4 push"
touch "$S/apt_pending" "$S/apt_fail"
run
check "exit 1"                      equals "$RC" 1
check "FAULT with apt's exit code"  has "$S/out" "FAULT — apt upgrade failed \(exit 3\)"
check "board says what failed"     has "$S/out" "✖ $CT \(profilarr\): apt upgrade failed \(exit 3\)$"
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
check "push says what failed"      has "$S/curl.body" "^FAILED $CT \(profilarr\): apt upgrade failed \(exit 3\)$"
check "never a bare FAILED line"    hasnt "$S/curl.body" "^FAILED $CT \(profilarr\)$"
end

# --- 13. CT stopped while the prompt waited: left alone, a skip -------------
begin "CT stopped between the check and the apply is left alone"
# The hook stands in for whoever stops it: it runs after the check, right
# before the apply step looks at the CT.
# shellcheck disable=SC2016  # $1 is the hook's own argument
printf '#!/bin/sh\necho "hook $1" >> "%s/calls.log"\necho stopped > "%s/status"\n' "$S" "$S" > "$S/hooks/$CT"
chmod +x "$S/hooks/$CT"; touch "$S/apt_pending"
run
check "exit 0"                      equals "$RC" 0
check "says so"                     has "$S/out" "STOPPED SINCE SCAN"
check "no snapshot"                 hasnt "$S/calls.log" "^zfs snapshot"
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
check "not started"                 hasnt "$S/calls.log" "^pct start"
check "no apt upgrade"              hasnt "$S/calls.log" "apt-get upgrade -y"
check "script not run"              hasnt "$S/calls.log" "bash /tmp/\.pve_update_"
check "still stopped"               equals "$(cat "$S/status")" stopped
check "listed as a skip"            has "$S/out" "$CT \(profilarr\): stopped since the check"
check "no push"                     missing "$S/curl.args"
end

# --- 16. --apt-only --apply: packages only ----------------------------------
begin "--apt-only --apply upgrades packages and nothing else"
touch "$S/apt_pending"
run --apply -y --apt-only --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "apt applied"                 has "$S/calls.log" "apt-get upgrade -y"
check "no zfs call at all"          hasnt "$S/calls.log" "^zfs "
check "script not run"              hasnt "$S/calls.log" "bash /tmp/\.pve_update_"
end

# --- 19. Ctrl-C while an apt upgrade fails ----------------------------------
begin "Ctrl-C mid-apply: waits for the job, reports INTERRUPTED, pushes P4, exits 130"
touch "$S/apt_pending" "$S/apt_fail" "$S/apt_wait"
run_signal INT
check "exit 130"                    equals "$RC" 130
check "said it was waiting"         has "$S/out" "HOLDING — WAITING FOR 1 CT"
check "the job finished"            has "$S/out" "FAULT — apt upgrade failed \(exit 3\)"
check "board marked interrupted"    has "$S/out" "STATUS BOARD // AFTER ACTION — INTERRUPTED"
check "failure on the board"        has "$S/out" "✖ $CT \(profilarr\): apt upgrade failed \(exit 3\)"
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
end

# --- 20. kill while an apt upgrade succeeds: report, no push ------------------
begin "kill mid-apply on a good update: reports INTERRUPTED, no push, exits 143"
touch "$S/apt_pending" "$S/apt_wait"
run_signal TERM
check "exit 143"                    equals "$RC" 143
check "the job finished"            has "$S/out" "APPLIED — apt upgrades"
check "board marked interrupted"    has "$S/out" "STATUS BOARD // AFTER ACTION — INTERRUPTED"
check "no push"                     missing "$S/curl.args"
end

# --- 21. Edited config kept: upgrade succeeds, board + P3 push name it -------
begin "edited config kept: apt passes confold, board lists it, P3 push"
touch "$S/apt_pending" "$S/apt_keep"
run --apply -y --apt-only --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "apt keeps edited configs"    has "$S/calls.log" "apt-get upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
check "ucf keeps them too"          has "$S/calls.log" "UCF_FORCE_CONFFOLD=1"
check "scan runs in the CT"         has "$S/calls.log" 'cnewer "\$m"'
check "card says it kept the file"  has "$S/out" "KEPT YOUR CONFIG — /etc/ntfy/server\.yml \(edited\)"
check "board has a review section"  has "$S/out" "CONFIG REVIEW"
check "board names CT and file"     has "$S/out" "$CT \(profilarr\): /etc/ntfy/server\.yml$"
check "not a fault"                 has "$S/out" "FAULT 0"
check "push is P3"                  has "$S/curl.args" "^Priority: 3$"
check "push title says review"      has "$S/curl.args" "configs to review"
check "push names the file"         has "$S/curl.body" "^REVIEW $CT \(profilarr\): /etc/ntfy/server\.yml"
end

# --- 22. Kept config and a failure: one P4 push carrying both ---------------
begin "kept config alongside a failed apt: P4 push lists both"
touch "$S/apt_pending" "$S/apt_keep" "$S/apt_fail"
run --apply -y --apt-only --no-update-check "$CT"
check "exit 1"                      equals "$RC" 1
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
check "push lists the failure"      has "$S/curl.body" "^FAILED $CT \(profilarr\): apt upgrade failed"
check "push lists the review"       has "$S/curl.body" "^REVIEW $CT \(profilarr\): /etc/ntfy/server\.yml"
end

# --- 23. Clean apt run: no kept files, no review, no push --------------------
begin "clean apt run: no review section, no push"
touch "$S/apt_pending"
run --apply -y --apt-only --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "no review section"           hasnt "$S/out" "CONFIG REVIEW"
check "no push"                     missing "$S/curl.args"
end

# --- 24. Docker image update: snapshot first, kept after success, quiet ------
begin "docker update: root-disk snapshot before the recreate, kept, no push"
touch "$S/docker"
run
check "exit 0"                      equals "$RC" 0
check "container recreated"         exists "$S/recreated"
check "snapshot named -docker"      has "$S/calls.log" "^zfs snapshot VM-Pool/subvol-$CT-disk-0@pve-update-[0-9]{8}-[0-9]{6}-docker$"
check "snapshot before the recreate" equals \
  "$(awk '/^zfs snapshot / {print "snap"} /up -d --no-deps/ {print "up"}' "$S/calls.log" | paste -sd'|' -)" "snap|up"
check "snapshot kept"               has "$S/snapshots" "@pve-update-.*-docker$"
check "card names it"               has "$S/out" "TAKEN VM-Pool/subvol-$CT-disk-0@pve-update-.*-docker \(kept until"
check "state checked after"         has "$S/calls.log" "State.Status"
check "no push"                     missing "$S/curl.args"
end

# --- 25. The previous container-update snapshot is replaced, others kept ----
begin "docker update: older -docker snapshot destroyed, unrelated ones kept"
touch "$S/docker"
printf '%s\n' "VM-Pool/subvol-$CT-disk-0@pve-update-20261101-010101-docker" "VM-Pool/subvol-$CT-disk-0@manual-keep" > "$S/snapshots"
run
check "exit 0"                      equals "$RC" 0
check "old one destroyed"           hasnt "$S/snapshots" "20261101-010101-docker"
check "manual one kept"             has "$S/snapshots" "@manual-keep$"
check "new one kept"                equals "$(grep -c -- '-docker$' "$S/snapshots")" 1
check "card says it removed it"     has "$S/out" "REMOVED VM-Pool/subvol-$CT-disk-0@pve-update-20261101-010101-docker"
end

# --- 26. Container not running after the recreate: FAULT, P5, rollback text --
begin "container restarting after its update: FAULT, P5 push with the rollback"
touch "$S/docker"; echo restarting > "$S/docker_state"
run
check "exit 1"                      equals "$RC" 1
check "card says so"                has "$S/out" "FAULT — web is restarting after the recreate"
check "no automatic rollback"       hasnt "$S/calls.log" "^zfs rollback"
check "CT left running"             equals "$(cat "$S/status")" running
check "snapshot kept"               has "$S/snapshots" "-docker$"
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push gives the rollback"     has "$S/curl.body" "zfs rollback -r VM-Pool/subvol-$CT-disk-0@pve-update-[0-9-]+-docker; pct start $CT"
end

# --- 27. Nothing newer in the registry: no pull, no snapshot -----------------
begin "docker up to date: no snapshot, nothing recreated"
touch "$S/docker" "$S/docker_current"
run
check "exit 0"                      equals "$RC" 0
check "no snapshot"                 hasnt "$S/calls.log" "^zfs snapshot"
check "not recreated"               missing "$S/recreated"
end

# --- 28. Root disk not on ZFS: says so, still updates -----------------------
begin "docker update on a non-ZFS root disk: NO SNAPSHOT, recreated anyway"
touch "$S/docker"; rm -f "$S/zfs_ds"
run
check "exit 0"                      equals "$RC" 0
check "says no snapshot"            has "$S/out" "NO SNAPSHOT — root disk is not on ZFS"
check "container recreated"         exists "$S/recreated"
end

# --- 29. Community script found: warned, listed, never run -------------------
begin "community script found: warned on the card and board, never run"
touch "$S/cs"
run
check "exit 0"                      equals "$RC" 0
check "card warns"                  has "$S/out" "COMMUNITY SCRIPT FOUND — not run"
check "board lists it"              has "$S/out" "SKIPPED — NEEDS ACTION"
check "board names CT and app"      has "$S/out" "$CT \(profilarr\): community script \(profilarr\) found, not run — update by hand"
check "script never run"            hasnt "$S/calls.log" "bash /tmp/\.pve_update_"
check "no zfs call"                 hasnt "$S/calls.log" "^zfs "
check "no push"                     missing "$S/curl.args"
end

# --- 30. Same in check mode ---------------------------------------------------
begin "community script found in check mode: same warning"
touch "$S/cs"
run --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "card warns"                  has "$S/out" "COMMUNITY SCRIPT FOUND — not run"
check "board names CT and app"      has "$S/out" "$CT \(profilarr\): community script \(profilarr\) found, not run — update by hand"
end

# --- 31. Community script + apt pending: apt applies, script never runs ------
begin "community script and an apt upgrade: apt applies, script never runs"
touch "$S/cs" "$S/apt_pending"
run
check "exit 0"                      equals "$RC" 0
check "apt applied"                 has "$S/calls.log" "apt-get upgrade -y"
check "script never run"            hasnt "$S/calls.log" "bash /tmp/\.pve_update_"
check "no zfs call"                 hasnt "$S/calls.log" "^zfs "
end

# --- 32. *arr report: who keeps the app current ------------------------------
begin "*arr report: built-in automatic updater vs no update path"
echo "radarr|7.0.1|develop|builtin|True|7.0.1|" > "$S/arr"
run --no-update-check "$CT"
check "newest build"                has "$S/out" "radarr.* 7\.0\.1 \(develop\).*NEWEST BUILD"
check "updates itself"              has "$S/out" "updates itself"
check "no community-script talk"    hasnt "$S/out" "community script"
echo "radarr|7.0.1|develop|builtin|False|7.0.1,7.0.2|" > "$S/arr"
run --no-update-check "$CT"
check "behind"                      has "$S/out" "7\.0\.2.*BEHIND"
check "no automatic path"           has "$S/out" "No automatic update path"
check "no community-script talk (2)" hasnt "$S/out" "community script"
end

# A Homebridge check with two updates (one a scoped plugin), a held plugin
# major and a local build, for the Homebridge scenarios.
hb_probe_mixed() {
  touch "$S/hb"
  cat > "$S/hb_probe" <<'EOF'
#owner|homebridge|/home/homebridge
pkg|homebridge|2.5.0|2.5.1|update|
pkg|@homebridge-plugins/homebridge-lutron|3.2.3|3.2.4|update|
pkg|homebridge-x|1.0.0|2.0.0|held|2.0.0 needs Homebridge ^3.0.0
pkg|@xenuiswatching/homebridge-hubspace|2.3.3||local|installed from file — not updated
#done
EOF
}

# --- 33. Homebridge check: what it would do, nothing installed ---------------
begin "homebridge check: pending, held and local shown; held is a skip; nothing installed"
hb_probe_mixed
run --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "section header"              has "$S/out" "CHECKING HOMEBRIDGE"
check "core pending"                has "$S/out" "homebridge.* 2\.5\.0 ━▶ .*2\.5\.1.*PENDING"
check "scoped plugin pending"       has "$S/out" "@homebridge-plugins/homebridge-lutron.* 3\.2\.3 ━▶ .*3\.2\.4.*PENDING"
check "held plugin"                 has "$S/out" "homebridge-x.*⊘ HELD — 2\.0\.0 needs Homebridge \^3\.0\.0"
check "local build"                 has "$S/out" "@xenuiswatching/homebridge-hubspace.*LOCAL BUILD — not updated"
check "held is a skip on the board" has "$S/out" "$CT \(profilarr\): homebridge: homebridge-x 2\.0\.0 held \(2\.0\.0 needs Homebridge \^3\.0\.0\)"
check "nothing installed"           hasnt "$S/calls.log" "npm install"
end

# --- 34. Homebridge package without the usual storage dir: no section --------
begin "homebridge package but no /var/lib/homebridge layout: no Homebridge section"
touch "$S/hb"; echo "#none" > "$S/hb_probe"
run --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "no section"                  hasnt "$S/out" "HOMEBRIDGE"
end

# --- 35. Homebridge check didn't finish: NOT CHECKED, nothing queued ---------
begin "homebridge check that didn't finish: NOT CHECKED, nothing to apply"
touch "$S/hb"; echo 124 > "$S/hb_probe_exit"
run
check "exit 0"                      equals "$RC" 0
check "not checked"                 has "$S/out" "NOT CHECKED — Homebridge check didn't finish"
check "nothing to apply"            has "$S/out" "NOTHING TO APPLY"
end

# --- 36. --apt-only: no Homebridge check -------------------------------------
begin "--apt-only skips the Homebridge check"
hb_probe_mixed; touch "$S/apt_pending"
run --apply -y --apt-only --no-update-check "$CT"
check "exit 0"                      equals "$RC" 0
check "no probe"                    hasnt "$S/calls.log" "#owner\|"
end

# A Homebridge CT for the apply scenarios: core 2.5.0 → 2.5.1 and lutron
# 3.2.3 → 3.2.4 queued, hubspace a local build; homebridge.service runs; the
# log before the restart shows the old versions, after it the new ones.
hb_apply_setup() {
  touch "$S/hb"
  cat > "$S/hb_probe" <<'EOF'
#owner|homebridge|/home/homebridge
pkg|homebridge|2.5.0|2.5.1|update|
pkg|@homebridge-plugins/homebridge-lutron|3.2.3|3.2.4|update|
pkg|@xenuiswatching/homebridge-hubspace|2.3.3||local|installed from file — not updated
#done
EOF
  hb_log 2.5.0 3.2.3 100 10:12 > "$S/hb_log_before"
  hb_log 2.5.1 3.2.4 200 10:15 > "$S/hb_log_after"
  echo homebridge.service >> "$S/fs/enabled"; echo homebridge.service >> "$S/running"
}
hb_log() {  # core lutron pid time
  printf '[11/29/2026, %s:43 AM] [HB Supervisor] [SUCCESS] Started Homebridge v%s with PID: %s.\n' "$4" "$1" "$3"
  printf '[11/29/2026, %s:46 AM] Loaded plugin: @homebridge-plugins/homebridge-lutron@%s\n' "$4" "$2"
  printf '[11/29/2026, %s:46 AM] Loaded plugin: @xenuiswatching/homebridge-hubspace@2.3.3\n' "$4"
  printf '[11/29/2026, %s:46 AM] [Lutron] Initializing child bridge 0E:44:7D:71:90:6E\n' "$4"
  printf '[11/29/2026, %s:47 AM] [Lutron] Child bridge started successfully (plugin v%s).\n' "$4" "$2"
}
hblogdir() { find "$S/logs" -maxdepth 1 -name "*-ct$CT-homebridge" 2>/dev/null | head -n1; }
order() { awk '/^zfs snapshot / {print "snap"} /apt-get upgrade -y/ {print "apt"} /npm install/ {print "npm"} /systemctl restart homebridge/ {print "restart"}' "$S/calls.log" | paste -sd'|' -; }

# --- 37. Homebridge update: snapshot, install, restart, verified, kept -------
begin "homebridge update: snapshot, npm install as the owner, restart, verified, snapshot kept"
hb_apply_setup; touch "$S/apt_pending"
run
check "exit 0"                      equals "$RC" 0
check "snapshot named -homebridge"  has "$S/calls.log" "^zfs snapshot VM-Pool/subvol-$CT-disk-0@pve-update-[0-9]{8}-[0-9]{6}-homebridge$"
check "apt, snapshot, npm, restart" equals "$(order)" "apt|snap|npm|restart"
check "installs as the owner"       has "$S/calls.log" "runuser -u homebridge -- env HOME=/home/homebridge "
check "installs exactly the queue"  has "$S/calls.log" "npm install --omit=dev --save .* _ homebridge@2\.5\.1 @homebridge-plugins/homebridge-lutron@3\.2\.4$"
check "card says updated"           has "$S/out" "UPDATED — homebridge@2\.5\.1 @homebridge-plugins/homebridge-lutron@3\.2\.4"
check "snapshot kept"               has "$S/snapshots" "@pve-update-.*-homebridge$"
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
check "no push"                     missing "$S/curl.args"
end

# --- 38. npm fails: no restart, rolled back, P4 ------------------------------
begin "homebridge npm failure: no restart, evidence kept, rolled back, P4"
hb_apply_setup; echo fail > "$S/hb_npm"
run
L=$(hblogdir)
check "exit 1"                      equals "$RC" 1
check "never restarted"             hasnt "$S/calls.log" "systemctl restart homebridge"
check "rolled back with -r"         has "$S/calls.log" "^zfs rollback -r VM-Pool/subvol-$CT-disk-0@pve-update-.*-homebridge$"
check "CT running again"            equals "$(cat "$S/status")" running
check "homebridge running again"    has "$S/running" "^homebridge\.service$"
check "snapshot destroyed"          hasnt "$S/snapshots" "-homebridge$"
check "npm output kept"             has "$L/npm.log" "ENOENT"
check "summary written"             exists "$L/summary.txt"
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
check "push says why"               has "$S/curl.body" "homebridge update failed \(npm exit 254\); rolled back"
end

# --- 39. A plugin fails to load after the restart: rolled back, P4 ------------
begin "homebridge plugin load error after the update: rolled back, P4"
hb_apply_setup
printf '[11/29/2026, 10:15:46 AM] ERROR LOADING PLUGIN @homebridge-plugins/homebridge-lutron:\n' >> "$S/hb_log_after"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
check "push names it"               has "$S/curl.body" "ERROR LOADING PLUGIN @homebridge-plugins/homebridge-lutron"
check "after-log kept"              has "$(hblogdir)/homebridge-after.log" "ERROR LOADING PLUGIN"
end

# --- 40. A child bridge doesn't come up: rolled back, P4 ----------------------
begin "homebridge child bridge missing after the update: rolled back, P4"
hb_apply_setup
printf '[11/29/2026, 10:15:46 AM] [HomeConnect] Initializing child bridge 0E:96:17:12:B3:99\n' >> "$S/hb_log_after"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push names it"               has "$S/curl.body" "child bridges started: 1 of 2"
end

# --- 41. No new start in the log (truncated, old line only): rolled back -----
begin "homebridge log shows no new start after the restart: rolled back, P4"
hb_apply_setup; cp "$S/hb_log_before" "$S/hb_log_after"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push names it"               has "$S/curl.body" "no new start in its log"
end

# --- 42. Restart fails: rolled back, P4 ---------------------------------------
begin "homebridge restart fails: rolled back, P4"
hb_apply_setup; touch "$S/hb_restart_fail"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push names it"               has "$S/curl.body" "homebridge didn't restart"
end

# --- 43. Root disk not on ZFS and npm fails: nothing to roll back to, P4 -----
begin "homebridge failure on a non-ZFS root disk: NO SNAPSHOT, not rolled back, P4"
hb_apply_setup; echo fail > "$S/hb_npm"; rm -f "$S/zfs_ds"
run
check "exit 1"                      equals "$RC" 1
check "says no snapshot"            has "$S/out" "NO SNAPSHOT — root disk is not on ZFS"
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
check "push is P4"                  has "$S/curl.args" "^Priority: 4$"
check "push says not rolled back"   has "$S/curl.body" "not rolled back \(no snapshot\)"
end

# --- 44. CT won't stop for the rollback: snapshot kept, P5 --------------------
begin "homebridge failure, CT won't stop: no rollback, snapshot kept, P5"
hb_apply_setup; echo fail > "$S/hb_npm"; touch "$S/fail_stop"
run
check "exit 1"                      equals "$RC" 1
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
check "snapshot kept"               has "$S/snapshots" "-homebridge$"
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push says snapshot kept"     has "$S/curl.body" "snapshot kept"
end

# --- 45. Rolled back but the CT won't start: P5 -------------------------------
begin "homebridge failure, rolled back but the CT won't start: P5"
hb_apply_setup; echo fail > "$S/hb_npm"; touch "$S/fail_start"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push says it didn't start"   has "$S/curl.body" "didn't start"
end

# --- 46. The previous Homebridge snapshot is replaced, others kept ------------
begin "homebridge update: older -homebridge snapshot destroyed, unrelated ones kept"
hb_apply_setup
printf '%s\n' "VM-Pool/subvol-$CT-disk-0@pve-update-20261101-010101-homebridge" "VM-Pool/subvol-$CT-disk-0@manual-keep" > "$S/snapshots"
run
check "exit 0"                      equals "$RC" 0
check "old one destroyed"           hasnt "$S/snapshots" "20261101-010101-homebridge"
check "manual one kept"             has "$S/snapshots" "@manual-keep$"
check "new one kept"                equals "$(grep -c -- '-homebridge$' "$S/snapshots")" 1
end

# --- 47. A P5 from Docker isn't lowered by a recovered Homebridge failure ----
begin "docker P5 and a rolled-back homebridge failure in one CT: push stays P5"
hb_apply_setup; echo fail > "$S/hb_npm"; touch "$S/docker"; echo restarting > "$S/docker_state"
run
check "exit 1"                      equals "$RC" 1
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push names both"             has "$S/curl.body" "web \(restarting\).*homebridge update failed"
end

# --- 48. Crash loop: healthy at first, then a new start line: rolled back ----
begin "homebridge healthy at first, then restarted by hb-service (crash loop): rolled back, P4"
hb_apply_setup; hb_log 2.5.1 3.2.4 300 10:16 > "$S/hb_log_after2"
run
check "exit 1"                      equals "$RC" 1
check "not reported updated"        hasnt "$S/out" "UPDATED —"
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push names it"               has "$S/curl.body" "restarted again"
end

# --- 49. A plugin disabled in the UI never logs Loaded plugin: still updates -
begin "homebridge with a plugin disabled in the UI: update verified, no rollback"
hb_apply_setup
printf '%s\n' "#owner|homebridge|/home/homebridge" "pkg|homebridge|2.5.0|2.5.1|update|" \
  "pkg|@homebridge-plugins/homebridge-lutron|3.2.3|3.2.4|update|" "pkg|@xenuiswatching/homebridge-hubspace|2.3.3||local|installed from file — not updated" \
  "pkg|homebridge-off|1.0.0|1.0.0|current|" "#done" > "$S/hb_probe"
printf '[11/29/2026, 10:12:46 AM] Disabled plugin: homebridge-off@1.0.0\n' >> "$S/hb_log_before"
printf '[11/29/2026, 10:15:46 AM] Disabled plugin: homebridge-off@1.0.0\n' >> "$S/hb_log_after"
run
check "exit 0"                      equals "$RC" 0
check "updated"                     has "$S/out" "UPDATED — "
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
end

# --- 50. Rolled back, but Homebridge itself doesn't come back: P5 ------------
begin "homebridge rolled back but homebridge.service doesn't run again: P5"
hb_apply_setup
printf '[11/29/2026, 10:15:46 AM] ERROR LOADING PLUGIN @homebridge-plugins/homebridge-lutron:\n' >> "$S/hb_log_after"
echo homebridge.service >> "$S/fs/broken"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push names it"               has "$S/curl.body" "still not running: homebridge\.service"
end

# --- 51. Verification fails with no snapshot: Homebridge left broken, P5 -----
begin "homebridge check fails on a non-ZFS root disk: left on the failed update, P5"
hb_apply_setup; rm -f "$S/zfs_ds"
printf '[11/29/2026, 10:15:46 AM] ERROR LOADING PLUGIN @homebridge-plugins/homebridge-lutron:\n' >> "$S/hb_log_after"
run
check "exit 1"                      equals "$RC" 1
check "no rollback"                 hasnt "$S/calls.log" "^zfs rollback"
check "push is P5"                  has "$S/curl.args" "^Priority: 5$"
check "push says left broken"       has "$S/curl.body" "Homebridge left on the failed update"
end

# --- 52. A log read that hangs is cut off, the next one counts ----------------
begin "homebridge log read that hangs after the restart: cut off, update verified"
hb_apply_setup; touch "$S/hb_hang_once"
t0=$SECONDS; run; took=$((SECONDS - t0))
check "exit 0"                      equals "$RC" 0
check "updated"                     has "$S/out" "UPDATED — "
check "cut off, not waited out (${took}s)" test "$took" -lt 45
end

# --- 53. Plugin version must match exactly, not as a prefix ------------------
begin "homebridge plugin loaded at 3.2.40 when 3.2.4 was expected: rolled back"
hb_apply_setup; hb_log 2.5.1 3.2.40 200 10:15 > "$S/hb_log_after"
run
check "exit 1"                      equals "$RC" 1
check "rolled back"                 has "$S/calls.log" "^zfs rollback -r .*-homebridge$"
check "push names it"               has "$S/curl.body" "homebridge-lutron@3\.2\.4 not loaded"
end

# --- 54. The Homebridge check runs as the storage owner ----------------------
begin "homebridge check runs node and npm as the storage owner"
hb_probe_mixed
run --no-update-check "$CT"
check "runuser to the owner"        has "$S/calls.log" 'exec runuser -u "\$u" -- env HOME="\$\{h:-/tmp\}" /opt/homebridge/bin/node'
check "from a dir the owner can read" has "$S/calls.log" '^ *cd / *$'
end

# --- 55. homebridge not listed in package.json: plugins still verified -------
begin "homebridge missing from package.json dependencies: plugin update verified"
hb_apply_setup
printf '%s\n' "#owner|homebridge|/home/homebridge" "pkg|@homebridge-plugins/homebridge-lutron|3.2.3|3.2.4|update|" \
  "pkg|@xenuiswatching/homebridge-hubspace|2.3.3||local|installed from file — not updated" "#done" > "$S/hb_probe"
run
check "exit 0"                      equals "$RC" 0
check "updated"                     has "$S/out" "UPDATED — @homebridge-plugins/homebridge-lutron@3\.2\.4$"
end

# --- 56. Docker failure keeps the previous -docker snapshot ------------------
begin "docker container down after its update: the previous -docker snapshot is kept"
touch "$S/docker"; echo restarting > "$S/docker_state"
printf '%s\n' "VM-Pool/subvol-$CT-disk-0@pve-update-20261101-010101-docker" > "$S/snapshots"
run
check "exit 1"                      equals "$RC" 1
check "previous kept"               has "$S/snapshots" "20261101-010101-docker$"
check "new one kept"                equals "$(grep -c -- '-docker$' "$S/snapshots")" 2
end

# --- 57. Homebridge failure keeps the previous -homebridge snapshot ----------
begin "homebridge failure: rolled back, the previous -homebridge snapshot is kept"
hb_apply_setup; echo fail > "$S/hb_npm"
printf '%s\n' "VM-Pool/subvol-$CT-disk-0@pve-update-20261101-010101-homebridge" > "$S/snapshots"
run
check "exit 1"                      equals "$RC" 1
check "rolled back to the new one"  has "$S/calls.log" "^zfs rollback -r .*-[0-9]{8}-[0-9]{6}-homebridge$"
check "previous kept"               has "$S/snapshots" "20261101-010101-homebridge$"
end

# --- 58. apt failed in the CT: Homebridge step skipped -----------------------
begin "apt failure in a Homebridge CT: Homebridge not touched, listed as a skip"
hb_apply_setup; touch "$S/apt_pending" "$S/apt_fail"
run
check "exit 1"                      equals "$RC" 1
check "no npm install"              hasnt "$S/calls.log" "npm install"
check "no snapshot"                 hasnt "$S/calls.log" "^zfs snapshot"
check "card says skipped"           has "$S/out" "SKIPPED — apt failed in this CT"
check "board lists it"              has "$S/out" "$CT \(profilarr\): homebridge update skipped \(apt failed\)"
end

# --- 59. Status board counts Homebridge ----------------------------------------
begin "status board: HB counts pending, then updated; HB UNCHECKED when the check didn't finish"
hb_probe_mixed
run --no-update-check "$CT"
check "check: HB 2"                 has "$S/out" "│  HB 2( |$)"
check "legend explains HB"          has "$S/out" "HB = Homebridge packages with updates"
end
begin "status board after a Homebridge apply: HB updated count"
hb_apply_setup
run
check "apply: HB 2"                 equals "$(grep -c '│  HB 2' "$S/out")" 2
check "legend says updated"         has "$S/out" "HB = Homebridge packages updated"
end
begin "status board: HB UNCHECKED when the Homebridge check didn't finish"
touch "$S/hb"; echo 124 > "$S/hb_probe_exit"
run --no-update-check "$CT"
check "HB UNCHECKED 1"              has "$S/out" "HB UNCHECKED 1"
end

echo ""
echo "passed: $PASS  failed: $FAIL"
for n in "${FAILED_NAMES[@]}"; do echo "  ✘ $n"; done
[[ $FAIL -eq 0 ]]
