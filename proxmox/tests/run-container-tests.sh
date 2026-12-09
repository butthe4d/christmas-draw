#!/usr/bin/env bash
# Test harness for the container side of the Proxmox installer.
#
#   proxmox/tests/run-container-tests.sh
#
# Builds fake releases (v0.0.1, v0.0.2 and a broken v0.0.3) on the host with
# Go, starts a plain debian:13 container with this repo mounted read-only at
# /repo and the releases at /rel, and runs container-tests.sh (the real
# install script with the community-scripts engine functions and systemctl
# stubbed, downloading from file:///rel), then test-update.sh on that
# install. Needs docker and Go; takes a few minutes.
#
# CD_DOCKER_RUN_OPTS overrides the extra `docker run` options (default:
# --security-opt apparmor=unconfined). CD_KEEP=1 keeps the container.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image="${CD_TEST_IMAGE:-debian:13}"
read -r -a run_opts <<<"${CD_DOCKER_RUN_OPTS:---security-opt apparmor=unconfined}"
ct="cdr-ct-test-$$"
rel="$(mktemp -d)"

# Never changes the exit status. Files the container wrote into $rel belong
# to its root, which a non-root runner (GitHub Actions) cannot delete: remove
# them from inside the container first.
cleanup() {
  if [[ "${CD_KEEP:-0}" == "1" ]]; then
    echo "Kept container: $ct (releases in $rel)"
  else
    docker exec "$ct" find /rel -mindepth 1 -delete >/dev/null 2>&1 || true
    docker rm -f "$ct" >/dev/null 2>&1 || true
    rm -rf "$rel" 2>/dev/null || echo "Warning: could not remove $rel" >&2
  fi
  return 0
}
trap cleanup EXIT

echo "### Building fake releases"
bash "$repo/proxmox/tests/make-fake-release.sh" v0.0.1 "$rel"
bash "$repo/proxmox/tests/make-fake-release.sh" v0.0.2 "$rel"
bash "$repo/proxmox/tests/make-fake-release.sh" v0.0.3 "$rel" broken
chmod -R a+rX "$rel"

show_logs() {
  echo "--- service log (last 40 lines) ---"
  docker exec "$ct" tail -n 40 /var/log/stub-systemd/christmas-draw.log 2>/dev/null || true
  echo "--- engine (\$STD) log (last 30 lines) ---"
  docker exec "$ct" tail -n 30 /var/log/stub-std.log 2>/dev/null || true
}

status=0
echo "### Install tests in $image"
docker run -d --name "$ct" --init "${run_opts[@]}" -v "$repo:/repo:ro" -v "$rel:/rel" "$image" sleep infinity >/dev/null
docker exec "$ct" bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates sqlite3 >/dev/null'
docker exec "$ct" bash /repo/proxmox/tests/container-tests.sh || { status=1; show_logs; }
if [[ -f "$repo/proxmox/tests/test-update.sh" ]]; then
  echo "### Update and rollback tests in $image"
  docker exec "$ct" bash /repo/proxmox/tests/test-update.sh || { status=1; show_logs; }
fi

if [[ $status == 0 ]]; then echo "ALL CONTAINER TESTS PASSED"; else echo "CONTAINER TESTS FAILED"; fi
exit "$status"
