#!/usr/bin/env bash
# Runs after container-tests.sh in the same container (v0.0.1 installed).
# Exercises update (with automatic restore), backups and christmas-draw-rollback
# against the fake releases v0.0.2 and the broken v0.0.3.
set -uo pipefail

REPO="${REPO:-/repo}"
# shellcheck source=proxmox/tests/test-helpers.sh
source "$REPO/proxmox/tests/test-helpers.sh"

BIN=/opt/christmas-draw/christmas-draw
BK=/var/backups/christmas-draw
[[ "$(curl -fsS http://127.0.0.1:8080/healthz 2>/dev/null)" == ok ]] || {
  bad "update: app is not running after the install tests"
  finish
}

run_update() { bash -c 'source /usr/local/lib/christmas-draw/christmas-draw-lib.sh && cdr_update' </dev/null; }
backups() { find "$BK" -mindepth 1 -maxdepth 1 -type d | wc -l; }
healthy() { [[ "$(curl -fsS http://127.0.0.1:8080/healthz 2>/dev/null)" == ok ]]; }

# Start from no backups (the install tests leave one from a re-run).
find "$BK" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
check "rollback: christmas-draw-rollback installed" test -x /usr/local/bin/christmas-draw-rollback

# --- up to date -------------------------------------------------------------------
set_latest v0.0.1
rc=0
out="$(run_update 2>&1)" || rc=$?
eq "update: up to date → exit 0" 0 "$rc"
check "update: up to date → message" grep -q "is up to date" <<<"$out"
eq "update: up to date → no backup" 0 "$(backups)"

# --- v0.0.1 → v0.0.2 -------------------------------------------------------------
db_marker_set before-update
set_latest v0.0.2
rc=0
run_update >/tmp/update1.out 2>&1 || rc=$?
eq "update: v0.0.1 → v0.0.2 exit 0" 0 "$rc"
eq "update: binary reports v0.0.2" v0.0.2 "$($BIN version)"
eq "update: version file v0.0.2" v0.0.2 "$(cat /opt/christmas-draw_version.txt)"
check "update: healthy after update" healthy
eq "update: one backup" 1 "$(backups)"
first="$(find "$BK" -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1)"
eq "update: backup holds the old binary" v0.0.1 "$("$first/christmas-draw" version 2>/dev/null)"
check "update: backup holds the database" test -f "$first/christmas-draw.db"
check "update: backup holds config.yaml" test -f "$first/config.yaml"
eq "update: backups are root-only" "root 700" "$(stat -c '%U %a' "$BK")"
eq "update: data kept" before-update "$(db_marker)"
TOKEN="$(admin_token)"
not_in "update: admin token not in update output" "$TOKEN" /tmp/update1.out

# --- bad checksum: nothing changes ----------------------------------------------------
cp /rel/download/v0.0.3/SHA256SUMS /tmp/sums.good
sed -i -E 's/^[0-9a-f]{64}/0000000000000000000000000000000000000000000000000000000000000000/' /rel/download/v0.0.3/SHA256SUMS
set_latest v0.0.3
rc=0
out="$(run_update 2>&1)" || rc=$?
check "update: bad checksum → non-zero exit" test "$rc" -ne 0
check "update: bad checksum → message" grep -q "Checksum check failed" <<<"$out"
eq "update: bad checksum leaves old binary" v0.0.2 "$($BIN version)"
check "update: bad checksum leaves the app running" healthy
eq "update: bad checksum → no new backup" 1 "$(backups)"
cp /tmp/sums.good /rel/download/v0.0.3/SHA256SUMS

# --- broken release: restored automatically ------------------------------------------
rc=0
out="$(run_update 2>&1)" || rc=$?
check "update: broken binary → non-zero exit" test "$rc" -ne 0
eq "update: broken binary is restored" v0.0.2 "$($BIN version)"
eq "update: version file restored" v0.0.2 "$(cat /opt/christmas-draw_version.txt)"
check "update: healthy after restore" healthy
eq "update: data kept after restore" before-update "$(db_marker)"
eq "update: restore drops its own backup" 1 "$(backups)"
set_latest v0.0.2

# --- rollback (binary only) keeps data ---------------------------------------------
db_marker_set after-update
rc=0
out="$(christmas-draw-rollback </dev/null 2>&1)" || rc=$?
eq "rollback: exit 0" 0 "$rc"
eq "rollback: binary only → v0.0.1" v0.0.1 "$($BIN version)"
eq "rollback: version file v0.0.1" v0.0.1 "$(cat /opt/christmas-draw_version.txt)"
check "rollback: healthy" healthy
eq "rollback: binary only keeps data" after-update "$(db_marker)"

# --- rollback again undoes it ---------------------------------------------------------
rc=0
christmas-draw-rollback </dev/null >/dev/null 2>&1 || rc=$?
eq "rollback: running it again exits 0" 0 "$rc"
eq "rollback: running it again undoes it" v0.0.2 "$($BIN version)"
eq "rollback: undo keeps data" after-update "$(db_marker)"

# --- --with-data without confirmation refuses -------------------------------------
db_marker_set later
rc=0
out="$(christmas-draw-rollback --with-data </dev/null 2>&1)" || rc=$?
check "rollback: --with-data without --yes and no terminal refuses" test "$rc" -ne 0
eq "rollback: refused → binary unchanged" v0.0.2 "$($BIN version)"
eq "rollback: refused → data unchanged" later "$(db_marker)"

# --- --with-data restores the database -------------------------------------------
rc=0
out="$(christmas-draw-rollback --with-data --yes </dev/null 2>&1)" || rc=$?
eq "rollback: --with-data exit 0" 0 "$rc"
check "rollback: --with-data warns about sent SMS" grep -qi "sent" <<<"$out"
eq "rollback: --with-data → v0.0.1" v0.0.1 "$($BIN version)"
eq "rollback: --with-data restores the database" after-update "$(db_marker)"
check "rollback: healthy after --with-data" healthy
eq "rollback: database still owned by the app user" christmas-draw "$(stat -c '%U' /var/lib/christmas-draw/christmas-draw.db)"

# --- retention --------------------------------------------------------------------
systemctl stop christmas-draw
for _ in 1 2 3 4; do
  bash -c 'source /usr/local/lib/christmas-draw/christmas-draw-lib.sh && cdr_backup >/dev/null'
done
check "backups: 4 or more before pruning" test "$(backups)" -ge 4
bash -c 'source /usr/local/lib/christmas-draw/christmas-draw-lib.sh && cdr_prune_backups'
eq "backups: at most 3 kept" 3 "$(backups)"
systemctl start christmas-draw
check "backups: healthy again" bash -c 'sleep 1; curl -fsS --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:8080/healthz >/dev/null' 

# --- no backup ----------------------------------------------------------------------
mkdir -p /tmp/bk-aside
find "$BK" -mindepth 1 -maxdepth 1 -exec mv {} /tmp/bk-aside/ \;
rc=0
out="$(christmas-draw-rollback </dev/null 2>&1)" || rc=$?
eq "rollback: no backup → exit 1" 1 "$rc"
check "rollback: no backup → message" grep -q "No backup to roll back to." <<<"$out"
eq "rollback: no backup → binary unchanged" v0.0.1 "$($BIN version)"
find /tmp/bk-aside -mindepth 1 -maxdepth 1 -exec mv {} "$BK/" \;

finish
