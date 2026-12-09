#!/usr/bin/env bash

# Copyright (c) 2026 butthe4d
# License: Apache-2.0 | https://github.com/butthe4d/christmas-draw/raw/main/LICENSE
# Source: https://github.com/butthe4d/christmas-draw

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

CDR_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/butthe4d/christmas-draw/main/proxmox}"

# Helper files come from the same place as this script (CDR_SOURCE_DIR: a
# local checkout, used by the test harness).
fetch_misc() { # name destination mode
  local tmp
  tmp="$(mktemp "$2.XXXXXX")"
  if [[ -n "${CDR_SOURCE_DIR:-}" ]]; then
    cat "$CDR_SOURCE_DIR/proxmox/misc/$1" >"$tmp"
  else
    curl -fsSL --retry 3 -o "$tmp" "$CDR_SCRIPTS_URL/misc/$1"
  fi
  chmod "$3" "$tmp"
  mv -f "$tmp" "$2"
}

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates jq whiptail nano hostname util-linux
msg_ok "Installed Dependencies"

msg_info "Installing christmas-draw helpers"
mkdir -p /usr/local/lib/christmas-draw
fetch_misc christmas-draw-lib.sh /usr/local/lib/christmas-draw/christmas-draw-lib.sh 644
fetch_misc christmas-draw.service /etc/systemd/system/christmas-draw.service 644
fetch_misc christmas-draw-settings /usr/local/bin/christmas-draw-settings 755
fetch_misc christmas-draw-rollback /usr/local/bin/christmas-draw-rollback 755
# shellcheck source=proxmox/misc/christmas-draw-lib.sh
source /usr/local/lib/christmas-draw/christmas-draw-lib.sh

if ! id -u "$CDR_USER" &>/dev/null; then
  useradd --system --user-group --home-dir "$CDR_DATA_DIR" --no-create-home --shell /usr/sbin/nologin "$CDR_USER"
fi
install -d -o root -g root -m 755 "$CDR_APP_DIR"
install -d -o root -g "$CDR_USER" -m 750 "$CDR_ETC_DIR"
install -d -o "$CDR_USER" -g "$CDR_USER" -m 750 "$CDR_DATA_DIR"
install -d -o root -g root -m 700 "$CDR_BACKUP_DIR"
msg_ok "Installed christmas-draw helpers"

msg_info "Finding the latest christmas-draw release"
rc=0
CDR_VERSION="${CDR_VERSION:-}"
if [[ -z "$CDR_VERSION" ]]; then
  CDR_VERSION="$(cdr_latest_version)" || rc=$?
fi
if [[ $rc == 2 ]]; then
  msg_error "No release of christmas-draw yet: tag one (git tag vX.Y.Z && git push origin vX.Y.Z) and run again."
  exit 1
elif [[ $rc != 0 ]]; then
  msg_error "Could not find the latest christmas-draw release on GitHub."
  exit 1
fi
msg_ok "Latest release: $CDR_VERSION"

msg_info "Installing christmas-draw $CDR_VERSION"
dl="$(mktemp -d)"
if ! cdr_fetch_release "$CDR_VERSION" "$dl"; then
  rm -rf "$dl"
  msg_error "Downloading christmas-draw $CDR_VERSION failed."
  exit 1
fi
# Re-run on an existing install: the kept config must pass with the new
# binary before anything stops; then back up and swap with the app stopped.
if [[ -f "$CDR_CONFIG" ]] && ! report="$(CDR_BIN="$dl/christmas-draw" cdr_check_config "$CDR_CONFIG")"; then
  rm -rf "$dl"
  msg_error "The existing $CDR_CONFIG does not pass with $CDR_VERSION; nothing was changed:"
  printf '%s\n' "$report" >&2
  exit 1
fi
if systemctl is-active --quiet "$CDR_SERVICE" 2>/dev/null; then
  systemctl stop "$CDR_SERVICE"
fi
if [[ -f "$CDR_VERSION_FILE" && -x "$CDR_BIN" && -f "$CDR_CONFIG" ]]; then
  backup="$(cdr_backup)" || exit 1
  cdr_prune_backups
  msg_ok "Backed up the previous installation to $backup"
fi
install -o root -g root -m 755 "$dl/christmas-draw" "$CDR_BIN.new" && mv -f "$CDR_BIN.new" "$CDR_BIN"
rm -rf "$dl"
echo "$CDR_VERSION" >"$CDR_VERSION_FILE"
msg_ok "Installed christmas-draw $CDR_VERSION"

if [[ -f "$CDR_CONFIG" ]]; then
  msg_ok "Keeping the existing $CDR_CONFIG"
else
  # Ask before msg_info: its spinner would draw over the questions.
  cdr_collect_settings
  msg_info "Writing $CDR_CONFIG"
  tmpcfg="$(mktemp "$CDR_CONFIG.XXXXXX")"
  if ! cdr_fetch_file "$CDR_VERSION" config.example.yaml "$tmpcfg"; then
    rm -f "$tmpcfg"
    msg_error "Could not download config.example.yaml for $CDR_VERSION."
    exit 1
  fi
  cdr_set_config_key base_url "$CDR_ANSWER_BASE_URL" "$tmpcfg"
  cdr_set_config_key language "$CDR_ANSWER_LANGUAGE" "$tmpcfg"
  cdr_set_config_key default_country_code "$CDR_ANSWER_COUNTRY_CODE" "$tmpcfg"
  cdr_set_config_key organiser_phone "$CDR_ANSWER_ORGANISER_PHONE" "$tmpcfg"
  cdr_secure_etc_file "$tmpcfg"
  mv -f "$tmpcfg" "$CDR_CONFIG"
  if [[ -n "$CDR_ANSWER_SMS_TOKEN" ]] && ! cdr_has_token; then
    cdr_set_token "$CDR_ANSWER_SMS_TOKEN"
  fi
  unset CDR_ANSWER_SMS_TOKEN
  msg_ok "Wrote $CDR_CONFIG (dry_run is on: nothing is sent)"
fi
[[ -f "$CDR_ENV" ]] || cdr_set_token ""

if ! report="$(cdr_check_config "$CDR_CONFIG")"; then
  msg_error "The configuration has problems:"
  printf '%s\n' "$report" >&2
  exit 1
fi

msg_info "Starting christmas-draw"
systemctl daemon-reload
systemctl enable -q "$CDR_SERVICE"
cdr_service start
if ! cdr_health; then
  msg_error "christmas-draw did not start; last service log lines:"
  cdr_service_log 40 >&2
  exit 1
fi
cdr_write_creds
msg_ok "Started christmas-draw"

motd_ssh
customize
# customize() wrote /usr/bin/update with the catalogue's slug; ours keeps the
# community-scripts catalogue's status for other apps away from our updates.
cdr_write_update_entrypoint || msg_warn "Could not write /usr/bin/update; run updates with: bash -c \"\$(curl -fsSL ${CDR_SCRIPTS_URL}/ct/christmas-draw.sh)\""
cleanup_lxc

echo -e "${INFO:-}${YW:-} christmas-draw $CDR_VERSION is running on $(cdr_config_value base_url) (dry-run: nothing is sent yet)${CL:-}"
if [[ -t 1 && "${_CS_HANGUP:-0}" != 1 ]] && admin_link="$(sed -n 's/^Admin link: //p' "$CDR_CREDS_FILE" 2>/dev/null)" && [[ -n "$admin_link" ]]; then
  # Only onto a live terminal: otherwise this output may land in a log.
  echo -e "${INFO:-}${YW:-} Admin link (also saved in $CDR_CREDS_FILE):${CL:-}"
  echo -e "${TAB:-   }${admin_link}"
else
  echo -e "${INFO:-}${YW:-} The admin link is in $CDR_CREDS_FILE (cat $CDR_CREDS_FILE)${CL:-}"
fi
echo -e "${INFO:-}${YW:-} Replace the sample people and adjust the texts with: christmas-draw-settings${CL:-}"
