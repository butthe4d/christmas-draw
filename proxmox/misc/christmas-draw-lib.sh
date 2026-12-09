#!/usr/bin/env bash
# christmas-draw helper library for the Proxmox LXC install (community-scripts
# style). Installed at /usr/local/lib/christmas-draw/christmas-draw-lib.sh and
# sourced by the install script, the update routine, christmas-draw-settings
# and christmas-draw-rollback. It only defines functions and variables; it
# never changes shell options. Adapted from chomik-dl's lib.
#
# Never print the admin link or the SMS token: output can end up in logs.

CDR_USER="${CDR_USER:-christmas-draw}"
CDR_SERVICE="${CDR_SERVICE:-christmas-draw}"
CDR_APP_DIR="${CDR_APP_DIR:-/opt/christmas-draw}"
CDR_BIN="${CDR_BIN:-$CDR_APP_DIR/christmas-draw}"
CDR_VERSION_FILE="${CDR_VERSION_FILE:-/opt/christmas-draw_version.txt}"
CDR_ETC_DIR="${CDR_ETC_DIR:-/etc/christmas-draw}"
CDR_CONFIG="${CDR_CONFIG:-$CDR_ETC_DIR/config.yaml}"
CDR_ENV="${CDR_ENV:-$CDR_ETC_DIR/christmas-draw.env}"
CDR_DATA_DIR="${CDR_DATA_DIR:-/var/lib/christmas-draw}"
CDR_DB="${CDR_DB:-$CDR_DATA_DIR/christmas-draw.db}"
CDR_BACKUP_DIR="${CDR_BACKUP_DIR:-/var/backups/christmas-draw}"
CDR_CREDS_FILE="${CDR_CREDS_FILE:-/root/christmas-draw.creds}"
CDR_LIB_FILE="${CDR_LIB_FILE:-/usr/local/lib/christmas-draw/christmas-draw-lib.sh}"
CDR_SETTINGS_CMD="${CDR_SETTINGS_CMD:-/usr/local/bin/christmas-draw-settings}"
CDR_ROLLBACK_CMD="${CDR_ROLLBACK_CMD:-/usr/local/bin/christmas-draw-rollback}"
CDR_UNIT_FILE="${CDR_UNIT_FILE:-/etc/systemd/system/christmas-draw.service}"
CDR_UPDATE_ENTRYPOINT="${CDR_UPDATE_ENTRYPOINT:-/usr/bin/update}"
CDR_PORT=8080
CDR_HEALTH_URL="http://127.0.0.1:$CDR_PORT/healthz"
# shellcheck disable=SC2034 # used by the backup code
CDR_KEEP_BACKUPS=3
CDR_REPO="butthe4d/christmas-draw"
CDR_API_URL="${CDR_API_URL:-https://api.github.com/repos/$CDR_REPO}"
CDR_DOWNLOAD_URL="${CDR_DOWNLOAD_URL:-https://github.com/$CDR_REPO/releases/download}"
CDR_RAW_URL="${CDR_RAW_URL:-https://raw.githubusercontent.com/$CDR_REPO}"
CDR_TOKEN_KEY=CHRISTMAS_DRAW_SMS_TOKEN
# Defaults for /usr/bin/update when the engine did not pass its bases in. The
# engine pin must match ct/christmas-draw.sh.
CDR_SCRIPTS_URL_DEFAULT="https://raw.githubusercontent.com/$CDR_REPO/main/proxmox"
CDR_CORE_URL_DEFAULT="https://raw.githubusercontent.com/community-scripts/core/665635b6aff5cf1486400d47e6c5aa38f9ba333d"
# Our own slug for the community-scripts website lookups, so advisories or a
# disabled state for some other app never apply to us.
CDR_SCRIPT_SLUG="butthe4d-christmas-draw"
CDR_BACKTITLE="christmas-draw"

cdr_err() { printf '%s\n' "$*" >&2; }

# ---------------------------------------------------------------------------
# Locking and signals (from chomik-dl)
# ---------------------------------------------------------------------------

# cdr_with_lock CMD...: run CMD holding the maintenance lock (re-entrant).
cdr_with_lock() {
  if [[ "${CDR_LOCK_HELD:-0}" == 1 ]]; then
    "$@"
    return
  fi
  local lock="${CDR_LOCK_FILE:-/run/christmas-draw/maintenance.lock}" dir
  dir="$(dirname "$lock")"
  (umask 077 && mkdir -p "$dir") || return 1
  if [[ $EUID -eq 0 && (-L "$dir" || "$(stat -c '%u %a' "$dir")" != "0 700") ]]; then
    cdr_err "Refusing to use lock directory $dir: it must be a root-owned 0700 directory."
    return 1
  fi
  (
    exec 9>>"$lock" || exit 1
    if ! flock -w "${CDR_LOCK_TIMEOUT:-600}" 9; then
      cdr_err "Another christmas-draw maintenance task is running (lock $lock)."
      exit 1
    fi
    export CDR_LOCK_HELD=1
    "$@"
  )
}

# cdr_shielded CMD...: run CMD through the engine's SIGHUP shield when it is
# loaded, so a closed console doesn't kill an update half way.
cdr_shielded() {
  if declare -F _cs_shield_hangup >/dev/null; then
    _cs_shield_hangup "$@"
  else
    "$@"
  fi
}

# cdr_as_app_user CMD...: run CMD as the app user. Every write into the data
# dir, which that user owns, goes through it.
cdr_as_app_user() {
  (cd / && exec setpriv --reuid="$CDR_USER" --regid="$CDR_USER" --init-groups "$@")
}

# ---------------------------------------------------------------------------
# Service
# ---------------------------------------------------------------------------

# cdr_service start|stop|restart: clears systemd's start rate limit first, so
# quick settings changes or a restore after a failed update are not refused.
cdr_service() {
  systemctl reset-failed "$CDR_SERVICE" 2>/dev/null || true
  systemctl "$1" "$CDR_SERVICE"
}

# cdr_health [seconds]: wait until /healthz answers "ok".
cdr_health() {
  local timeout="${1:-${CDR_HEALTH_TIMEOUT:-30}}" end
  end=$((SECONDS + timeout))
  while :; do
    [[ "$(curl -fsS --max-time 3 "$CDR_HEALTH_URL" 2>/dev/null)" == ok ]] && return 0
    ((SECONDS >= end)) && break
    sleep 1
  done
  cdr_err "christmas-draw did not answer on $CDR_HEALTH_URL within ${timeout}s."
  return 1
}

# cdr_service_log: the last service log lines (never contain tokens: the
# admin link goes to stdout, which the unit discards).
cdr_service_log() { journalctl -u "$CDR_SERVICE" -n "${1:-20}" --no-pager 2>&1 || true; }

# ---------------------------------------------------------------------------
# Releases
# ---------------------------------------------------------------------------

cdr_arch() {
  local a
  a="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$a" in
  amd64 | x86_64) printf amd64 ;;
  arm64 | aarch64) printf arm64 ;;
  *)
    cdr_err "Unsupported architecture: $a (releases exist for amd64 and arm64)."
    return 1
    ;;
  esac
}

# _cdr_get URL: print the body. Status 4 for "not found" (HTTP 404 or a
# missing file:// path), 3 for GitHub's rate limit, 1 otherwise.
_cdr_get() {
  local url="$1" body hdr code rc=1
  if [[ "$url" == file://* ]]; then
    [[ -f "${url#file://}" ]] || return 4
    cat "${url#file://}"
    return
  fi
  body="$(mktemp)" || return 1
  hdr="$(mktemp)" || {
    rm -f "$body"
    return 1
  }
  code="$(curl -sSL --max-time 30 -H 'Accept: application/vnd.github+json' \
    -D "$hdr" -o "$body" -w '%{http_code}' "$url" 2>/dev/null)" || code=000
  case "$code" in
  200) cat "$body" && rc=0 ;;
  404) rc=4 ;;
  403 | 429) grep -qiE '^(x-ratelimit-remaining:[[:space:]]*0[[:space:]]*$|retry-after:)' "$hdr" && rc=3 ;;
  esac
  rm -f "$body" "$hdr"
  return "$rc"
}

# cdr_latest_version: print the latest release tag. Status 2 when the repo
# has no release yet, 1 on any other failure.
cdr_latest_version() {
  local json rc=0 tag
  json="$(_cdr_get "$CDR_API_URL/releases/latest")" || rc=$?
  case "$rc" in
  0) ;;
  4) return 2 ;;
  3)
    cdr_err "GitHub API rate limit reached, try again later."
    return 1
    ;;
  *)
    cdr_err "Could not read the latest release from GitHub."
    return 1
    ;;
  esac
  tag="$(jq -r '.tag_name // empty' <<<"$json" 2>/dev/null)"
  if [[ ! "$tag" =~ ^v[0-9]+(\.[0-9]+)*([-+][0-9A-Za-z.-]+)?$ ]]; then
    cdr_err "GitHub reported no usable release tag."
    return 1
  fi
  printf '%s' "$tag"
}

cdr_installed_version() { cat "$CDR_VERSION_FILE" 2>/dev/null || true; }

# cdr_is_newer A B: status 0 when version A is newer than version B.
cdr_is_newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | tail -n 1)" == "${1#v}" ]]
}

# cdr_fetch_release TAG DIR: download the binary for this architecture and
# SHA256SUMS into DIR, verify, leave DIR/christmas-draw (755). Touches
# nothing outside DIR.
cdr_fetch_release() {
  local tag="$1" dir="$2" arch asset base
  arch="$(cdr_arch)" || return 1
  asset="christmas-draw_linux_$arch"
  base="$CDR_DOWNLOAD_URL/$tag"
  if ! curl -fsSL --retry 3 --max-time 300 -o "$dir/$asset" "$base/$asset" ||
    ! curl -fsSL --retry 3 --max-time 60 -o "$dir/SHA256SUMS" "$base/SHA256SUMS"; then
    cdr_err "Could not download christmas-draw $tag ($asset)."
    return 1
  fi
  if ! (cd "$dir" && grep -E "^[0-9a-f]{64}  $asset\$" SHA256SUMS | sha256sum -c --status -); then
    cdr_err "Checksum check failed for christmas-draw $tag ($asset); nothing was changed."
    return 1
  fi
  mv -f "$dir/$asset" "$dir/christmas-draw" && chmod 755 "$dir/christmas-draw"
}

# cdr_fetch_file TAG PATH DEST: a file from the repo at TAG (raw).
cdr_fetch_file() {
  curl -fsSL --retry 3 --max-time 60 -o "$3" "$CDR_RAW_URL/$1/$2"
}

# ---------------------------------------------------------------------------
# Config and env file
# ---------------------------------------------------------------------------

# cdr_set_config_key KEY VALUE [FILE]: replace the top-level `KEY:` line with
# KEY: "VALUE" (the line is added when missing). Values with ", \ or a
# newline are refused: they would need YAML escaping.
cdr_set_config_key() {
  local key="$1" value="$2" file="${3:-$CDR_CONFIG}" tmp
  if [[ "$value" == *'"'* || "$value" == *'\'* || "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    cdr_err "Value for $key may not contain quotes, backslashes or line breaks."
    return 1
  fi
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  awk -v k="$key" -v v="$value" '
    BEGIN { done = 0 }
    !done && $0 ~ "^" k ":" { print k ": \"" v "\""; done = 1; next }
    { print }
    END { if (!done) print k ": \"" v "\"" }
  ' "$file" >"$tmp" && cat "$tmp" >"$file"
  local rc=$?
  rm -f "$tmp"
  return "$rc"
}

# cdr_config_value KEY [FILE]: the value of a top-level scalar key (quotes
# and trailing comments removed).
cdr_config_value() {
  sed -n "s/^$1:[[:space:]]*//p" "${2:-$CDR_CONFIG}" | head -n 1 |
    sed -E 's/[[:space:]]+#.*$//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'
}

# cdr_secure_etc_file FILE: root:christmas-draw 640.
cdr_secure_etc_file() {
  chmod 640 "$1" && chown "root:$CDR_USER" "$1"
}

# cdr_with_env [ENVFILE] -- CMD...: run CMD with the env file's variables
# (the SMS token) exported, as systemd's EnvironmentFile= would. The file is
# root-owned and written by cdr_quote, so sourcing it is safe.
cdr_with_env() {
  local envfile="$CDR_ENV"
  if [[ "$1" != -- ]]; then envfile="$1"; fi
  shift
  [[ "$1" == -- ]] && shift
  (
    unset "$CDR_TOKEN_KEY"
    if [[ -f "$envfile" ]]; then
      set -a
      # shellcheck source=/dev/null
      . "$envfile"
      set +a
    fi
    exec "$@"
  )
}

# cdr_check_config FILE [ENVFILE]: christmas-draw check with the SMS token
# from ENVFILE (default the live env file); prints its report.
cdr_check_config() { cdr_with_env "${2:-$CDR_ENV}" -- "$CDR_BIN" check -config "$1" 2>&1; }

# Quote an env-file value so systemd's EnvironmentFile= and a POSIX shell read
# it identically (chomik-dl's format): 'value' when it has no single quote,
# else "value" with \ " $ ` escaped. Newlines cannot be represented.
cdr_quote() {
  local v="$1" out="" c i
  if [[ "$v" != *"'"* ]]; then
    printf "'%s'" "$v"
    return 0
  fi
  for ((i = 0; i < ${#v}; i++)); do
    c="${v:i:1}"
    case "$c" in
    '\' | '"' | '$' | '`') out+="\\$c" ;;
    *) out+="$c" ;;
    esac
  done
  printf '"%s"' "$out"
}

# cdr_env_with_token VALUE: print the path of a new temp env file (next to
# the live one, root:christmas-draw 640) holding the live file's other lines
# and the token VALUE (none when empty). The caller moves or removes it.
cdr_env_with_token() {
  local v="$1" tmp
  if [[ "$v" == *$'\n'* || "$v" == *$'\r'* ]]; then
    cdr_err "The token may not contain line breaks."
    return 1
  fi
  mkdir -p "$(dirname "$CDR_ENV")"
  tmp="$(mktemp "$CDR_ENV.XXXXXX")" || return 1
  {
    [[ -f "$CDR_ENV" ]] && grep -v "^$CDR_TOKEN_KEY=" "$CDR_ENV"
    [[ -n "$v" ]] && printf '%s=%s\n' "$CDR_TOKEN_KEY" "$(cdr_quote "$v")"
  } >"$tmp"
  if ! cdr_secure_etc_file "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s' "$tmp"
}

# cdr_set_token VALUE: write (or with an empty VALUE remove) the SMS token in
# the env file, keeping it root:christmas-draw 640.
cdr_set_token() {
  local tmp
  tmp="$(cdr_env_with_token "$1")" || return 1
  mv -f "$tmp" "$CDR_ENV" || {
    rm -f "$tmp"
    return 1
  }
}

cdr_has_token() { grep -q "^$CDR_TOKEN_KEY=" "$CDR_ENV" 2>/dev/null; }

# cdr_write_creds: save the admin link to the creds file (600). Prints
# nothing. Runs admin-link as the app user: run as root it could leave
# root-owned database files the app cannot open.
cdr_write_creds() {
  local link
  if ! link="$(cdr_with_env -- setpriv --reuid="$CDR_USER" --regid="$CDR_USER" --init-groups \
    "$CDR_BIN" admin-link -config "$CDR_CONFIG" -db "$CDR_DB" 2>/dev/null)"; then
    cdr_err "Could not read the admin link (christmas-draw admin-link failed)."
    return 1
  fi
  # The line is localised ("Admin page: URL"); take the URL.
  link="$(grep -oE 'https?://[^[:space:]]+/admin/[A-Z2-7]{16}' <<<"$link" | head -n 1)"
  if [[ -z "$link" ]]; then
    cdr_err "christmas-draw admin-link printed no usable link."
    return 1
  fi
  (
    umask 077
    printf '# christmas-draw: open this link to run the draw. Keep it private.\nAdmin link: %s\n' \
      "$link" >"$CDR_CREDS_FILE"
  ) && chmod 600 "$CDR_CREDS_FILE"
}

# ---------------------------------------------------------------------------
# Prompts (from chomik-dl): whiptail on a terminal, plain read otherwise,
# defaults when nobody can answer.
# ---------------------------------------------------------------------------

cdr_field_timeout() { printf '%s' "${CDR_FIELD_TIMEOUT:-300}"; }

cdr_can_prompt() { { : </dev/tty; } 2>/dev/null; }

cdr_use_whiptail() {
  [[ "${TERM:-dumb}" != dumb ]] && command -v whiptail >/dev/null 2>&1 && cdr_can_prompt
}

cdr_is_unattended() {
  [[ "${PHS_SILENT:-0}" == 1 ]] && return 0
  [[ "${var_unattended:-}" =~ ^(yes|true|1)$ || "${UNATTENDED:-}" =~ ^(yes|true|1)$ ]] && return 0
  [[ "${MODE:-}" =~ ^(mydefaults|userdefaults|appdefaults) || "${MODE:-}" =~ ^(3|4)$ ]] && return 0
  ! cdr_can_prompt
}

# cdr_whiptail TIMEOUT ARGS...: whiptail on the terminal; prints its answer.
cdr_whiptail() {
  local t="$1" rc=0
  shift
  timeout --foreground "$t" whiptail --backtitle "$CDR_BACKTITLE" --title "christmas-draw" "$@" \
    2>&1 >/dev/tty </dev/tty || rc=$?
  if [[ $rc == 124 ]]; then
    stty sane </dev/tty 2>/dev/null || true
    printf '\033[0m\033[H\033[2J' >/dev/tty 2>/dev/null || true
  fi
  return "$rc"
}

cdr_show_message() {
  if cdr_use_whiptail; then
    cdr_whiptail "$(cdr_field_timeout)" --scrolltext --msgbox "$1" 20 76 >/dev/null || true
  else
    cdr_err "$1"
  fi
}

# cdr_ask_yesno QUESTION [default y|n]: status 0 for yes; no answer → default.
cdr_ask_yesno() {
  local q="$1" def="${2:-n}" ans rc=0
  if cdr_use_whiptail; then
    local -a dflt=()
    [[ "$def" == n ]] && dflt=(--defaultno)
    cdr_whiptail "$(cdr_field_timeout)" "${dflt[@]}" --yesno "$q" 14 74 >/dev/null || rc=$?
    case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) [[ "$def" == y ]]; return ;;
    esac
  fi
  cdr_can_prompt || { [[ "$def" == y ]]; return; }
  while :; do
    printf '%s [%s] ' "$q" "$([[ "$def" == y ]] && echo Y/n || echo y/N)" >/dev/tty
    IFS= read -r -t "$(cdr_field_timeout)" ans </dev/tty || { [[ "$def" == y ]]; return; }
    case "${ans,,}" in
    "") [[ "$def" == y ]]; return ;;
    y | yes) return 0 ;;
    n | no) return 1 ;;
    esac
  done
}

# cdr_ask_input PROMPT DEFAULT [secret]: prints the answer ("-" clears it).
# No answer (cancel, timeout, no terminal) prints DEFAULT with status 1.
cdr_ask_input() {
  local prompt="$1" def="$2" secret="${3:-}" ans rc=0
  if cdr_use_whiptail; then
    if [[ "$secret" == secret ]]; then
      ans="$(cdr_whiptail "$(cdr_field_timeout)" --passwordbox \
        "$prompt"$'\n\n'"Leave empty to keep the current value; enter - to clear it." 14 74 "")" || rc=$?
      [[ $rc == 0 && -z "$ans" ]] && ans="$def"
    else
      ans="$(cdr_whiptail "$(cdr_field_timeout)" --inputbox "$prompt"$'\n\n'"Enter - to clear the value." 14 74 "$def")" || rc=$?
    fi
    if [[ $rc != 0 ]]; then
      printf '%s' "$def"
      return 1
    fi
  else
    if ! cdr_can_prompt; then
      printf '%s' "$def"
      return 1
    fi
    local hint="$def"
    local -a ropts=(-r -t "$(cdr_field_timeout)")
    [[ "$secret" == secret ]] && { hint="${def:+keep current}"; ropts+=(-s); }
    printf '%s [%s]: ' "$prompt" "$hint" >/dev/tty
    if ! IFS= read "${ropts[@]}" ans </dev/tty; then
      echo >/dev/tty
      printf '%s' "$def"
      return 1
    fi
    [[ "$secret" == secret ]] && echo >/dev/tty
    [[ -z "$ans" ]] && ans="$def"
  fi
  [[ "$ans" == - ]] && ans=""
  printf '%s' "$ans"
}

# cdr_valid KIND VALUE: status 0 when VALUE is acceptable; prints why not.
cdr_valid() {
  case "$1" in
  base_url) [[ "$2" =~ ^https?://[^[:space:]\"\\]+$ ]] || { echo "The address must start with http:// or https://."; return 1; } ;;
  language) [[ "$2" =~ ^(en|pl)$ ]] || { echo "Language must be en or pl."; return 1; } ;;
  country_code) [[ -z "$2" || "$2" =~ ^\+[0-9]{1,4}$ ]] || { echo "Country code looks like +48."; return 1; } ;;
  phone) [[ -z "$2" || "$2" =~ ^[+0-9][0-9\ -]{5,20}$ ]] || { echo "That does not look like a phone number."; return 1; } ;;
  token) [[ "$2" != *[$'\n\r']* ]] || { echo "The token may not contain line breaks."; return 1; } ;;
  esac
}

# _cdr_ask KIND PROMPT DEFAULT [secret]: ask until valid; no answer → DEFAULT.
_cdr_ask() {
  local kind="$1" prompt="$2" def="$3" secret="${4:-}" v msg
  while :; do
    v="$(cdr_ask_input "$prompt" "$def" "$secret")" || {
      printf '%s' "$def"
      return 0
    }
    if msg="$(cdr_valid "$kind" "$v")"; then
      printf '%s' "$v"
      return 0
    fi
    cdr_show_message "$msg"
  done
}

# cdr_container_ip: first IPv4 address, else 127.0.0.1.
cdr_container_ip() {
  local -a addrs=()
  local a
  read -r -a addrs <<<"$(hostname -I 2>/dev/null)" || true
  for a in "${addrs[@]}"; do
    [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "$a"; return 0; }
  done
  printf '127.0.0.1'
}

# cdr_collect_settings: set CDR_ANSWER_{BASE_URL,LANGUAGE,COUNTRY_CODE,
# ORGANISER_PHONE,SMS_TOKEN}. Defaults (and unattended answers) come from
# var_base_url, var_language, var_country_code, var_organiser_phone and
# var_sms_token; a default that fails validation falls back to the built-in one.
# shellcheck disable=SC2034 # CDR_ANSWER_* are read by the install script
cdr_collect_settings() {
  local d_url="${var_base_url:-http://$(cdr_container_ip):$CDR_PORT}" d_lang="${var_language:-en}"
  local d_cc="${var_country_code-+48}" d_phone="${var_organiser_phone:-}" d_tok="${var_sms_token:-}"
  cdr_valid base_url "$d_url" >/dev/null || d_url="http://$(cdr_container_ip):$CDR_PORT"
  cdr_valid language "$d_lang" >/dev/null || d_lang=en
  cdr_valid country_code "$d_cc" >/dev/null || d_cc="+48"
  cdr_valid phone "$d_phone" >/dev/null || d_phone=""
  cdr_valid token "$d_tok" >/dev/null || d_tok=""
  CDR_ANSWER_BASE_URL="$d_url" CDR_ANSWER_LANGUAGE="$d_lang" CDR_ANSWER_COUNTRY_CODE="$d_cc"
  CDR_ANSWER_ORGANISER_PHONE="$d_phone" CDR_ANSWER_SMS_TOKEN="$d_tok"
  if cdr_is_unattended; then
    return 0
  fi
  CDR_ANSWER_BASE_URL="$(_cdr_ask base_url "Public address people's links will use (phones must reach it)" "$d_url")"
  CDR_ANSWER_LANGUAGE="$(_cdr_ask language "Language of the web pages and default SMS texts (en or pl)" "$d_lang")"
  CDR_ANSWER_COUNTRY_CODE="$(_cdr_ask country_code "Country code added to numbers written without one" "$d_cc")"
  CDR_ANSWER_ORGANISER_PHONE="$(_cdr_ask phone "Your phone number, for the SMS test on the admin page (optional)" "$d_phone")"
  CDR_ANSWER_SMS_TOKEN="$(_cdr_ask token "gsmservice API token (optional; needed to send SMS)" "$d_tok" secret)"
}

# ---------------------------------------------------------------------------
# /usr/bin/update (from chomik-dl): the engine's format with our slug.
# ---------------------------------------------------------------------------

cdr_write_update_entrypoint() {
  local target="${1:-$CDR_UPDATE_ENTRYPOINT}" base core website u tmp
  local re='^(https?|file)://[^[:space:]"$`\]+$'
  base="${COMMUNITY_SCRIPTS_URL:-$CDR_SCRIPTS_URL_DEFAULT}"
  core="${COMMUNITY_SCRIPTS_CORE_URL:-$CDR_CORE_URL_DEFAULT}"
  website="${COMMUNITY_SCRIPTS_WEBSITE_URL:-https://community-scripts.org}"
  base="${base%/}" core="${core%/}" website="${website%/}"
  for u in "$base" "$core" "$website"; do
    [[ "$u" =~ $re ]] || { cdr_err "Not writing $target: unusable URL: $u"; return 1; }
  done
  tmp="$(mktemp "$(dirname "$target")/.update.XXXXXX")" || return 1
  {
    printf '%s\n' '#!/usr/bin/env bash' \
      '# christmas-draw update entrypoint, written by the christmas-draw install in the' \
      "# community-scripts engine's format, with christmas-draw's own script slug." \
      "export SCRIPT_SLUG=\"$CDR_SCRIPT_SLUG\"" \
      'export UPDATE_SCRIPT_NAME="christmas-draw"' \
      "export COMMUNITY_SCRIPTS_URL=\"$base\"" \
      "export COMMUNITY_SCRIPTS_CORE_URL=\"$core\"" \
      "export COMMUNITY_SCRIPTS_WEBSITE_URL=\"$website\""
    # shellcheck disable=SC2016
    printf '%s\n' \
      '# Pull the shared helper; it decides whether this app can still be updated. If it' \
      '# cannot be fetched, fall back to the legacy direct pull so `update` still works.' \
      '_cs_helper="$(curl -fsSL --connect-timeout 10 "${COMMUNITY_SCRIPTS_CORE_URL}/misc/update.sh" 2>/dev/null)"' \
      'if [[ -n "$_cs_helper" ]]; then' \
      '  bash -c "$_cs_helper"' \
      'else' \
      '  echo "Update helper unavailable - falling back to direct update."' \
      '  bash -c "$(curl -fsSL "${COMMUNITY_SCRIPTS_URL}/ct/${UPDATE_SCRIPT_NAME}.sh")"' \
      'fi'
  } >"$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$target" || {
    rm -f "$tmp"
    return 1
  }
}

# ---------------------------------------------------------------------------
# Backups, update and rollback
# ---------------------------------------------------------------------------
# A backup is a directory in CDR_BACKUP_DIR (root, 700) named
# <UTC time>-<version>, holding the binary, the version, config.yaml, the
# systemd unit and the database files (christmas-draw.db*), copied with the
# service stopped so they are consistent. Newest = last by name.

# cdr_backup: (service stopped) make a backup; prints its path.
cdr_backup() {
  local v dir
  v="$(cdr_installed_version)"
  install -d -o root -g root -m 700 "$CDR_BACKUP_DIR" || return 1
  dir="$CDR_BACKUP_DIR/$(date -u +%Y%m%dT%H%M%S.%NZ)-${v:-unknown}"
  mkdir -m 700 "$dir" || return 1
  if ! {
    cp -a "$CDR_BIN" "$dir/christmas-draw" &&
      printf '%s\n' "$v" >"$dir/version" &&
      cp -a "$CDR_CONFIG" "$dir/config.yaml" &&
      { [[ ! -f "$CDR_UNIT_FILE" ]] || cp -a "$CDR_UNIT_FILE" "$dir/christmas-draw.service"; } &&
      _cdr_copy_db "$(dirname "$CDR_DB")" "$dir"
  }; then
    rm -rf "$dir"
    cdr_err "Could not back up the current installation; nothing was changed."
    return 1
  fi
  printf '%s' "$dir"
}

# _cdr_copy_db FROM_DIR TO_DIR: copy christmas-draw.db and its -wal/-shm.
_cdr_copy_db() {
  local name f
  name="$(basename "$CDR_DB")"
  for f in "$1/$name" "$1/$name-wal" "$1/$name-shm"; do
    [[ -f "$f" ]] || continue
    cp -a "$f" "$2/" || return 1
  done
}

# _cdr_restore_db BACKUP: replace the database files with the backup's.
_cdr_restore_db() {
  local name f
  name="$(basename "$CDR_DB")"
  for f in "$CDR_DB" "$CDR_DB-wal" "$CDR_DB-shm"; do rm -f "$f" || return 1; done
  for f in "$1/$name" "$1/$name-wal" "$1/$name-shm"; do
    [[ -f "$f" ]] || continue
    cp -a "$f" "$(dirname "$CDR_DB")/" || return 1
  done
}

# _cdr_restore_binary BACKUP: put the backup's binary, version and unit back.
_cdr_restore_binary() {
  cp -a "$1/christmas-draw" "$CDR_BIN.new" && mv -f "$CDR_BIN.new" "$CDR_BIN" &&
    cp "$1/version" "$CDR_VERSION_FILE" || return 1
  if [[ -f "$1/christmas-draw.service" ]]; then
    cp -a "$1/christmas-draw.service" "$CDR_UNIT_FILE" && systemctl daemon-reload
  fi
}

cdr_list_backups() {
  find "$CDR_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20*' 2>/dev/null | sort
}

# cdr_latest_backup: path of the newest backup; status 1 when there is none.
cdr_latest_backup() {
  local b
  b="$(cdr_list_backups | tail -n 1)"
  [[ -n "$b" && -x "$b/christmas-draw" && -f "$b/version" ]] || return 1
  printf '%s' "$b"
}

# cdr_prune_backups [KEEP]: delete all but the newest KEEP backups.
cdr_prune_backups() {
  local keep="${1:-$CDR_KEEP_BACKUPS}" b
  cdr_list_backups | head -n "-$keep" | while IFS= read -r b; do rm -rf "$b"; done
}

# _cdr_fetch_helpers TAG DIR: the proxmox/misc files of TAG into DIR (a
# missing file is skipped: older tags may not ship every helper).
_cdr_fetch_helpers() {
  local tag="$1" dir="$2" f
  for f in christmas-draw-lib.sh christmas-draw-settings christmas-draw-rollback christmas-draw.service; do
    if [[ -n "${CDR_SOURCE_DIR:-}" ]]; then
      [[ -f "$CDR_SOURCE_DIR/proxmox/misc/$f" ]] && cp "$CDR_SOURCE_DIR/proxmox/misc/$f" "$dir/$f"
    else
      cdr_fetch_file "$tag" "proxmox/misc/$f" "$dir/$f" 2>/dev/null || rm -f "$dir/$f"
    fi
  done
  return 0
}

# _cdr_install_helpers DIR: install the helper scripts found in DIR.
_cdr_install_helpers() {
  local entry name dest mode
  for entry in "christmas-draw-lib.sh:$CDR_LIB_FILE:644" \
    "christmas-draw-settings:$CDR_SETTINGS_CMD:755" \
    "christmas-draw-rollback:$CDR_ROLLBACK_CMD:755"; do
    IFS=: read -r name dest mode <<<"$entry"
    [[ -f "$1/$name" ]] || continue
    if ! install -o root -g root -m "$mode" "$1/$name" "$dest.new" || ! mv -f "$dest.new" "$dest"; then
      cdr_err "Warning: could not refresh $dest."
    fi
  done
}

# cdr_update: update to the latest release (see the README). Status 0 when
# up to date or updated; 1 when nothing changed or the old version was
# restored.
cdr_update() { cdr_shielded cdr_with_lock _cdr_update; }

_cdr_update() {
  local latest current rc=0 tmp backup
  current="$(cdr_installed_version)"
  latest="$(cdr_latest_version)" || rc=$?
  if [[ $rc == 2 ]]; then
    cdr_err "No release of christmas-draw found on GitHub; staying on ${current:-the installed version}."
    return 1
  elif [[ $rc != 0 ]]; then
    return 1
  fi
  if ! cdr_is_newer "$latest" "$current"; then
    echo "christmas-draw $current is up to date (latest release: $latest)."
    return 0
  fi
  echo "Updating christmas-draw $current → $latest"
  tmp="$(mktemp -d)" || return 1
  # Everything is downloaded and checked before the app is stopped.
  if ! cdr_fetch_release "$latest" "$tmp"; then
    rm -rf "$tmp"
    return 1
  fi
  _cdr_fetch_helpers "$latest" "$tmp"
  cdr_service stop || true
  if ! backup="$(cdr_backup)"; then
    rm -rf "$tmp"
    cdr_service start || true
    return 1
  fi
  if install -o root -g root -m 755 "$tmp/christmas-draw" "$CDR_BIN.new" && mv -f "$CDR_BIN.new" "$CDR_BIN" &&
    echo "$latest" >"$CDR_VERSION_FILE" &&
    { [[ ! -f "$tmp/christmas-draw.service" ]] || { install -m 644 "$tmp/christmas-draw.service" "$CDR_UNIT_FILE" && systemctl daemon-reload; }; } &&
    cdr_service start && cdr_health; then
    _cdr_install_helpers "$tmp"
    rm -rf "$tmp"
    cdr_prune_backups
    echo "christmas-draw updated to $latest (backup of $current in $backup)."
    return 0
  fi
  rm -rf "$tmp"
  cdr_err "christmas-draw $latest did not start; last service log lines:"
  cdr_service_log 20 >&2
  cdr_service stop || true
  if _cdr_restore_binary "$backup" && _cdr_restore_db "$backup" && cdr_service start && cdr_health; then
    # The backup equals what is running again: drop it, so a later rollback
    # goes back to the version before this one.
    rm -rf "$backup"
    cdr_err "Restored christmas-draw $current."
  else
    cdr_err "Restoring christmas-draw $current failed too; the backup is in $backup."
  fi
  return 1
}

# cdr_rollback [--with-data] [--yes]: see christmas-draw-rollback.
cdr_rollback() { cdr_shielded cdr_with_lock _cdr_rollback "$@"; }

_cdr_rollback() {
  local with_data=0 yes=0 a target tv when current pre
  for a in "$@"; do
    case "$a" in
    --with-data) with_data=1 ;;
    --yes) yes=1 ;;
    *)
      cdr_err "Unknown option: $a (use --with-data and/or --yes)"
      return 2
      ;;
    esac
  done
  if ! target="$(cdr_latest_backup)"; then
    cdr_err "No backup to roll back to."
    return 1
  fi
  current="$(cdr_installed_version)"
  tv="$(cat "$target/version")"
  when="$(date -u -d "@$(stat -c %Y "$target/version")" '+%Y-%m-%d %H:%M UTC')"
  echo "Rolling back christmas-draw ${current:-?} → ${tv:-?} (backup from $when)."
  if [[ $with_data == 1 ]]; then
    local warn="The database will be put back as it was on $when. Everything since then is lost: wish-list changes, the draw, and the records of greetings and results already sent, which could then be sent again."
    echo "$warn"
    if [[ $yes != 1 ]]; then
      if ! cdr_can_prompt; then
        cdr_err "Refusing to restore the database without confirmation (no terminal); add --yes to confirm."
        return 1
      fi
      local ans=""
      printf 'Type rollback to continue: ' >/dev/tty
      IFS= read -r -t "$(cdr_field_timeout)" ans </dev/tty || true
      if [[ "$ans" != rollback ]]; then
        cdr_err "Cancelled; nothing was changed."
        return 1
      fi
    fi
  fi
  cdr_service stop || true
  # The current state becomes the newest backup: rolling back again undoes this.
  if ! pre="$(cdr_backup)"; then
    cdr_service start || true
    return 1
  fi
  if _cdr_restore_binary "$target" &&
    { [[ $with_data == 0 ]] || _cdr_restore_db "$target"; } &&
    cdr_service start && cdr_health; then
    # The target is now what runs: drop it so the next rollback is the undo.
    rm -rf "$target"
    cdr_prune_backups
    echo "christmas-draw is now $tv$([[ $with_data == 1 ]] && echo ", with the database from $when")."
    return 0
  fi
  cdr_err "christmas-draw $tv did not start; putting ${current:-the previous version} back."
  cdr_service_log 20 >&2
  cdr_service stop || true
  if _cdr_restore_binary "$pre" && _cdr_restore_db "$pre" && cdr_service start && cdr_health; then
    rm -rf "$pre"
    cdr_err "Restored christmas-draw ${current:-?}."
  else
    cdr_err "Restoring failed too; the backups are in $CDR_BACKUP_DIR."
  fi
  return 1
}
