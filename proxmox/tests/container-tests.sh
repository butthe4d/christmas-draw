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
check "unit: TimeoutStopSec=150" grep -qx 'TimeoutStopSec=150' "$UNIT"
check "unit: no namespace sandboxing (fails in unprivileged LXC)" bash -c '! grep -qE "^(ProtectSystem|ProtectHome|PrivateTmp)=" "$1"' _ "$UNIT"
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

# --- christmas-draw-settings -------------------------------------------------------
check "settings: christmas-draw-settings installed" test -x /usr/local/bin/christmas-draw-settings
PIDF=/run/stub-systemd/christmas-draw.pid
pid_before="$(cat "$PIDF")"
cp "$CFG" /tmp/bad.yaml
sed -i -E 's#^base_url:.*#base_url: "ftp://nope"#' /tmp/bad.yaml
sum_before="$(sha256sum "$CFG" | cut -d' ' -f1)"
rc=0
out="$(christmas-draw-settings apply /tmp/bad.yaml 2>&1 </dev/null)" || rc=$?
check "settings: invalid config is not applied (exit)" test "$rc" -ne 0
check "settings: invalid config shows the problem" grep -qi "base_url" <<<"$out"
eq "settings: invalid config leaves the live config" "$sum_before" "$(sha256sum "$CFG" | cut -d' ' -f1)"
eq "settings: invalid config does not restart" "$pid_before" "$(cat "$PIDF")"

cp "$CFG" /tmp/good.yaml
sed -i -E 's#^greeting:.*#greeting: "Hi {name}, new text: {link}"#; s#^base_url:.*#base_url: "https://draw.example.org"#' /tmp/good.yaml
rc=0
christmas-draw-settings apply /tmp/good.yaml >/tmp/settings.out 2>&1 </dev/null || rc=$?
eq "settings: valid config applied (exit)" 0 "$rc"
check "settings: valid config is live" grep -q "new text" "$CFG"
check "settings: service restarted" test "$pid_before" != "$(cat "$PIDF")"
eq "settings: healthy after apply" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"
eq "settings: config still root:christmas-draw 640" "root:christmas-draw 640" "$(stat -c '%U:%G %a' "$CFG")"
eq "settings: base_url change rewrites creds with the same token" \
  "Admin link: https://draw.example.org/admin/$TOKEN" "$(grep '^Admin link:' /root/christmas-draw.creds)"
not_in "settings: admin token not in apply output" "$TOKEN" /tmp/settings.out

rc=0
printf 'new-tok-456\n' | christmas-draw-settings set-token >/tmp/settings-tok.out 2>&1 || rc=$?
eq "settings: set-token exit" 0 "$rc"
check "settings: set-token writes the env file" grep -q "new-tok-456" /etc/christmas-draw/christmas-draw.env
not_in "settings: old token gone" "$SMS_TOKEN" /etc/christmas-draw/christmas-draw.env
not_in "settings: token not in logs or output" "new-tok-456" "$CFG" /tmp/settings-tok.out /var/log/stub-systemd/christmas-draw.log
eq "settings: env file still root:christmas-draw 640" "root:christmas-draw 640" "$(stat -c '%U:%G %a' /etc/christmas-draw/christmas-draw.env)"
christmas-draw-settings clear-token >/dev/null 2>&1 </dev/null
not_in "settings: clear-token removes it" "new-tok-456" /etc/christmas-draw/christmas-draw.env
eq "settings: healthy after token changes" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"

# --- import wish lists ------------------------------------------------------------
items_of() { # name: number of items of that person
  setpriv --reuid=christmas-draw --regid=christmas-draw --init-groups sqlite3 /var/lib/christmas-draw/christmas-draw.db \
    "SELECT COUNT(*) FROM items i JOIN people p ON p.id = i.person_id WHERE p.name = '$1';"
}
printf 'Zenek: kubek\n' >/tmp/bad-wishes.txt
pid_before="$(cat "$PIDF")"
rc=0
out="$(christmas-draw-settings import /tmp/bad-wishes.txt 2>&1 </dev/null)" || rc=$?
check "import: unknown name is refused" test "$rc" -ne 0
check "import: unknown name is reported" grep -q "Zenek" <<<"$out"
eq "import: refused import does not restart" "$pid_before" "$(cat "$PIDF")"
printf '# preset\nMaciej: szalik, woda po goleniu, pomysł własny\nAnia: książka\n' >/tmp/wishes.txt
rc=0
out="$(christmas-draw-settings import /tmp/wishes.txt 2>&1 </dev/null)" || rc=$?
eq "import: exit 0" 0 "$rc"
eq "import: Maciej got 2 wishes" 2 "$(items_of Maciej)"
eq "import: Ania got 1 wish" 1 "$(items_of Ania)"
eq "import: own idea marks the person, not a wish" "1|" \
  "$(setpriv --reuid=christmas-draw --regid=christmas-draw --init-groups sqlite3 /var/lib/christmas-draw/christmas-draw.db \
    "SELECT p.own_idea || '|' || i.note FROM items i JOIN people p ON p.id = i.person_id WHERE i.title = 'woda po goleniu';")"
eq "import: healthy afterwards" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"
eq "import: database still owned by the app user" christmas-draw "$(stat -c '%U' /var/lib/christmas-draw/christmas-draw.db)"
rc=0
out="$(christmas-draw-settings import /tmp/wishes.txt 2>&1 </dev/null)" || rc=$?
eq "import: second run exit 0" 0 "$rc"
check "import: second run skips filled lists" grep -q "pominięto" <<<"$out"
eq "import: second run adds nothing" 2 "$(items_of Maciej)"

# --- going live: token only in the env file, dry_run: false ---------------------
printf 'live-tok-789\n' | christmas-draw-settings set-token >/dev/null 2>&1
cp "$CFG" /tmp/live.yaml
sed -i -E 's#^dry_run:.*#dry_run: false#; s#^base_url:.*#base_url: "https://live.example.org"#' /tmp/live.yaml
rc=0
christmas-draw-settings apply /tmp/live.yaml >/tmp/live.out 2>&1 </dev/null || rc=$?
eq "settings: dry_run false with the token only in the env file is applied" 0 "$rc"
check "settings: live config in place" grep -qE '^dry_run: false' "$CFG"
eq "settings: creds follow base_url while live" \
  "Admin link: https://live.example.org/admin/$TOKEN" "$(grep '^Admin link:' /root/christmas-draw.creds)"
not_in "settings: token never copied into the config" "live-tok-789" "$CFG"
rc=0
christmas-draw-settings clear-token >/tmp/clear.out 2>&1 </dev/null || rc=$?
check "settings: clear-token while live is refused" test "$rc" -ne 0
check "settings: refused clear-token keeps the token" grep -q "live-tok-789" /etc/christmas-draw/christmas-draw.env
eq "settings: healthy after refused clear-token" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"

# --- re-run install while live ------------------------------------------------------
bk_before="$(find /var/backups/christmas-draw -mindepth 1 -maxdepth 1 -type d | wc -l)"
rc=0
run_install >/tmp/install4.out 2>&1 || rc=$?
eq "install: re-run while live exit 0" 0 "$rc"
eq "install: healthy after re-run while live" ok "$(curl -fsS http://127.0.0.1:8080/healthz)"
eq "install: re-run backs up first" "$((bk_before + 1))" "$(find /var/backups/christmas-draw -mindepth 1 -maxdepth 1 -type d | wc -l)"

# --- unit file is valid for systemd -----------------------------------------------
if apt-get install -y -qq systemd >/dev/null 2>&1 && command -v systemd-analyze >/dev/null; then
  out="$(SYSTEMD_LOG_LEVEL=warning systemd-analyze verify "$UNIT" 2>&1)" && rc=0 || rc=$?
  eq "unit: systemd-analyze verify" "0:" "$rc:$(grep -v 'multi-user.target' <<<"$out" | grep -i christmas)"
  # Installing systemd replaced our stubs; put them back for the next script.
  install -m 755 "$REPO/proxmox/tests/stubs/systemctl" /usr/local/bin/systemctl
  install -m 755 "$REPO/proxmox/tests/stubs/journalctl" /usr/local/bin/journalctl
fi

finish
