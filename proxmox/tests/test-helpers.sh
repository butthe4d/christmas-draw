#!/usr/bin/env bash
# Shared helpers for container-tests.sh and test-update.sh (sourced).

PASS=0
FAIL=0
FAILED=()
ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); FAILED+=("$1"); echo "FAIL: $1"; }
check() { # description, command...
  local d="$1"
  shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}
eq() { # description, expected, actual
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected [$2], got [$3])"; fi
}
not_in() { # description, needle, file...: the needle appears in none of the files
  local d="$1" needle="$2"
  shift 2
  if [[ -z "$needle" ]]; then bad "$d (empty needle)"; return; fi
  if grep -qF -- "$needle" "$@" 2>/dev/null; then bad "$d"; else ok "$d"; fi
}
finish() {
  echo
  echo "$(basename "$0"): $PASS passed, $FAIL failed"
  if ((FAIL > 0)); then
    echo "Failed checks:"
    printf '  - %s\n' "${FAILED[@]}"
  fi
  [[ $FAIL -eq 0 ]]
  exit
}

# Where the lib downloads from in the tests (fake releases in /rel).
export CDR_API_URL=file:///rel/api
export CDR_DOWNLOAD_URL=file:///rel/download
export CDR_RAW_URL=file:///rel/raw
export CDR_SOURCE_DIR="${REPO:-/repo}"
export CDR_HEALTH_TIMEOUT=20

# set_latest TAG|none: what the fake GitHub API reports as the latest release.
set_latest() {
  mkdir -p /rel/api/releases
  if [[ "$1" == none ]]; then
    rm -f /rel/api/releases/latest
  else
    printf '{"tag_name":"%s","name":"%s"}\n' "$1" "$1" >/rel/api/releases/latest
  fi
}

# run_install [VAR=value...]: the real install script, as the engine runs it
# (functions passed in FUNCTIONS_FILE_PATH), with no terminal.
run_install() {
  env "$@" FUNCTIONS_FILE_PATH="$(cat "${REPO:-/repo}/proxmox/tests/stub-functions.sh")" \
    bash "${REPO:-/repo}/proxmox/install/christmas-draw-install.sh" </dev/null
}

admin_token() { sed -n 's#^Admin link: .*/admin/##p' /root/christmas-draw.creds 2>/dev/null; }

# A marker in the meta table, read and written as the app user.
db_marker_set() { # put a marker in the database's meta table
  setpriv --reuid=christmas-draw --regid=christmas-draw --init-groups \
    sqlite3 /var/lib/christmas-draw/christmas-draw.db "INSERT OR REPLACE INTO meta(key, value) VALUES('test_marker', '$1');"
}
db_marker() {
  setpriv --reuid=christmas-draw --regid=christmas-draw --init-groups \
    sqlite3 /var/lib/christmas-draw/christmas-draw.db "SELECT value FROM meta WHERE key='test_marker';" 2>/dev/null
}
