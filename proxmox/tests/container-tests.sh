#!/usr/bin/env bash
# Runs inside a plain debian:13 container (started by run-container-tests.sh)
# with the repo at /repo (read-only) and fake releases at /rel. Installs
# christmas-draw with the real install script (engine functions and systemctl
# stubbed, downloads from file:///rel) and checks the result.
set -uo pipefail

REPO="${REPO:-/repo}"
# shellcheck source=proxmox/tests/test-helpers.sh
source "$REPO/proxmox/tests/test-helpers.sh"

export DEBIAN_FRONTEND=noninteractive
install -m 755 "$REPO/proxmox/tests/stubs/systemctl" /usr/local/bin/systemctl
install -m 755 "$REPO/proxmox/tests/stubs/journalctl" /usr/local/bin/journalctl
set_latest v0.0.1

SMS_TOKEN="tok-secret-123"

# --- first install ------------------------------------------------------------
rc=0
run_install var_base_url="http://draw.example:8080" var_language=pl \
  var_country_code="+48" var_organiser_phone="600100200" var_sms_token="$SMS_TOKEN" \
  >/tmp/install.out 2>&1 || rc=$?
eq "install: exit status" 0 "$rc"
[[ $rc == 0 ]] || { tail -n 40 /tmp/install.out; finish; }

eq "install: binary reports v0.0.1" v0.0.1 "$(/opt/christmas-draw/christmas-draw version)"
eq "install: version file" v0.0.1 "$(cat /opt/christmas-draw_version.txt)"
eq "install: /healthz answers ok" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"

CFG=/etc/christmas-draw/config.yaml
check "install: config has the answered base_url" grep -qx 'base_url: "http://draw.example:8080"' "$CFG"
check "install: config has the answered language" grep -qE '^language: "pl"' "$CFG"
check "install: config has the organiser phone" grep -qE '^organiser_phone: "600100200"' "$CFG"
check "install: config keeps dry_run: true" grep -qE '^dry_run: true' "$CFG"
eq "install: config is root:christmas-draw 640" "root:christmas-draw 640" "$(stat -c '%U:%G %a' "$CFG")"
eq "install: env file is root:christmas-draw 640" "root:christmas-draw 640" "$(stat -c '%U:%G %a' /etc/christmas-draw/christmas-draw.env)"
eq "install: data dir is christmas-draw:christmas-draw 750" "christmas-draw:christmas-draw 750" "$(stat -c '%U:%G %a' /var/lib/christmas-draw)"
eq "install: creds file is 600" 600 "$(stat -c '%a' /root/christmas-draw.creds)"
check "install: creds hold the admin link" grep -qE '^Admin link: http://draw\.example:8080/admin/[A-Z2-7]{16}$' /root/christmas-draw.creds
eq "install: database owned by the app user" christmas-draw "$(stat -c '%U' /var/lib/christmas-draw/christmas-draw.db)"

TOKEN="$(admin_token)"
check "install: admin token found" test -n "$TOKEN"
not_in "install: admin token not in the service log" "$TOKEN" /var/log/stub-systemd/christmas-draw.log
not_in "install: admin token not in the engine log" "$TOKEN" /var/log/stub-std.log
not_in "install: admin token not in install output (no terminal)" "$TOKEN" /tmp/install.out
check "install: SMS token in env file" grep -qF "$SMS_TOKEN" /etc/christmas-draw/christmas-draw.env
not_in "install: SMS token not in config" "$SMS_TOKEN" "$CFG"
not_in "install: SMS token not in logs or output" "$SMS_TOKEN" /var/log/stub-systemd/christmas-draw.log /var/log/stub-std.log /tmp/install.out
check "install: /usr/bin/update written" grep -q 'butthe4d-christmas-draw' /usr/bin/update

UNIT=/etc/systemd/system/christmas-draw.service
check "unit: StandardOutput=null" grep -qx 'StandardOutput=null' "$UNIT"
check "unit: TimeoutStopSec=120" grep -qx 'TimeoutStopSec=120' "$UNIT"
check "unit: KillMode=mixed" grep -qx 'KillMode=mixed' "$UNIT"
check "unit: env file is optional" grep -qx 'EnvironmentFile=-/etc/christmas-draw/christmas-draw.env' "$UNIT"

# --- re-run keeps config and db ------------------------------------------------
echo "# marker kept across re-runs" >>"$CFG"
sum_before="$(sha256sum "$CFG" | cut -d' ' -f1)"
rc=0
run_install var_base_url="http://other.example:8080" >/tmp/install2.out 2>&1 || rc=$?
eq "install: re-run exit status" 0 "$rc"
eq "install: re-run keeps config" "$sum_before" "$(sha256sum "$CFG" | cut -d' ' -f1)"
eq "install: re-run keeps the admin token" "$TOKEN" "$(admin_token)"
check "install: re-run keeps SMS token" grep -qF "$SMS_TOKEN" /etc/christmas-draw/christmas-draw.env
eq "install: running after re-run" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"

# --- no release yet --------------------------------------------------------------
set_latest none
rc=0
run_install >/tmp/install3.out 2>&1 || rc=$?
check "install: no release → non-zero exit" test "$rc" -ne 0
check "install: no release → message" grep -q "No release of christmas-draw yet" /tmp/install3.out
set_latest v0.0.1

# --- unit file is valid for systemd -----------------------------------------------
if apt-get install -y -qq systemd >/dev/null 2>&1 && command -v systemd-analyze >/dev/null; then
  out="$(SYSTEMD_LOG_LEVEL=warning systemd-analyze verify "$UNIT" 2>&1)" && rc=0 || rc=$?
  eq "unit: systemd-analyze verify" "0:" "$rc:$(grep -v 'multi-user.target' <<<"$out" | grep -i christmas)"
  # Installing systemd replaced our stubs; put them back for the next script.
  install -m 755 "$REPO/proxmox/tests/stubs/systemctl" /usr/local/bin/systemctl
  install -m 755 "$REPO/proxmox/tests/stubs/journalctl" /usr/local/bin/journalctl
fi

finish
