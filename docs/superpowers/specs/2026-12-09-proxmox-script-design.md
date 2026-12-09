# christmas-draw — Proxmox community-style install script

Date: 2026-12-09
Status: approved (user, 2026-12-09)

## Intent

Install and run christmas-draw on the user's Proxmox VE homelab the same way
as the community-scripts apps and the user's other projects (`wish-list`,
`chomik-dl`): one command in the Proxmox shell creates a Debian 13 LXC with the
app running, and `update` inside the container upgrades it. The scripts live
only in this repo; the public community-scripts catalogue is out of scope.

## Goals

- `bash -c "$(curl -fsSL https://raw.githubusercontent.com/butthe4d/christmas-draw/main/proxmox/ct/christmas-draw.sh)"`
  on the Proxmox host shows the standard community-scripts menus (default /
  advanced: CPU, RAM, disk, network…) and creates an unprivileged Debian 13
  LXC with christmas-draw running on port 8080 as a systemd service.
- The install asks a few simple settings (below), writes `config.yaml` with
  the sample people, starts the app in dry-run, and shows the admin link
  (live terminal only) and saves it to `/root/christmas-draw.creds` (600).
- `christmas-draw-settings` in the container: edit `config.yaml` in an editor;
  it is validated with `christmas-draw check` and only applied (service
  restarted) when it passes. Also: set/clear the gsmservice token, show the
  admin link.
- `update` in the container: compares the installed version with the latest
  GitHub Release; if newer, backs up, swaps the binary, restarts, health-checks,
  and restores the previous binary + database automatically if the new version
  does not come up.
- `christmas-draw-rollback` in the container (user's request): manual undo of
  the last update.
  - Default: restore the **previous binary only**; current data is kept (the
    schema is `CREATE TABLE IF NOT EXISTS`, so an older binary reads it).
  - `--with-data`: also restore the database from the pre-update backup. It
    first shows the backup's date and warns that everything since then is lost,
    including records of sent greetings/results (so they could be sent again),
    and requires typed confirmation.
- Release automation: pushing a tag `vX.Y.Z` builds linux amd64 and arm64
  binaries (version stamped in) and publishes a GitHub Release with them and a
  `SHA256SUMS` file. CI runs tests, vet and shellcheck on every push/PR.

## Non-goals

- Submitting to community-scripts/ProxmoxVE or DevScripts.
- Installing from a branch / building from source in the container (user
  picked prebuilt release binaries; there is no `main` channel).
- A menu for managing people (user: editing `config.yaml` is fine).
- HTTPS / public exposure (README's existing advice on tunnels applies).
- Sharing shell code with wish-list/chomik-dl (deliberate adapted copy).

## Anti-goals

- The admin token or the SMS token in the journal, in world-readable files,
  or in any log. Person tokens and pairs are never touched by the scripts.
- An update or rollback that leaves the app down with no way back.
- A rollback that silently discards data (sent-SMS records, wishes).
- The install sending any SMS: config starts with `dry_run: true`.

## Constraints

- Engine: `community-scripts/core` `build.func`, pinned to the same known-good
  commit as wish-list/chomik-dl (`665635b6aff5cf1486400d47e6c5aa38f9ba333d`),
  overridable by env (`COMMUNITY_SCRIPTS_CORE_URL`, `COMMUNITY_SCRIPTS_URL`,
  `COMMUNITY_SCRIPTS_CORE_DIR`) exactly like chomik-dl's ct script.
- Own slug `butthe4d-christmas-draw` (`SCRIPT_SLUG`), `REPO_SLUG=butthe4d/christmas-draw`,
  and own `/usr/bin/update` entrypoint, as in the sibling repos.
- CLAUDE.md rules hold: the admin token appears only on the start-up stdout
  line and via `admin-link`; `check`/`admin-link` don't touch the DB.
- No Proxmox host available to the builder.
- The repo (github.com/butthe4d/christmas-draw) is public (user, 2026-12-09):
  releases and raw files are fetched without authentication; no GitHub token
  handling.

## Approaches (user picked A)

- **A. Prebuilt binary from GitHub Releases — chosen.** Release workflow +
  `version` command; install/update download the binary for the container's
  arch, verify `SHA256SUMS`, swap it. Fast, small container, standard for
  community scripts. Cost: an update needs a tagged release.
- B. Build from source in the container (Go toolchain, git checkout). No
  release pipeline, but ~500 MB of tooling, compiles on every update, runs
  untested branch code.
- C. Docker in the LXC with the existing Dockerfile — nested containers,
  against community-scripts norms. Dropped.

## Decided "how"

### App changes (small)
- `christmas-draw version` prints the version; `var version = "dev"` in
  `cmd/christmas-draw`, set with `-ldflags "-X main.version=vX.Y.Z"`.
- `GET /healthz` → `200 ok`, no state, no tokens; used by install/update/
  rollback health checks. Tests for both.

### Release / CI (`.github/workflows/`)
- `ci.yml` on push/PR: `go vet`, `go test -race`, shellcheck of `proxmox/*`
  (excluding `.service`), and the container harness (below).
- `release.yml` on tag `v*`: test, then `CGO_ENABLED=0` builds of
  `christmas-draw_linux_amd64` and `christmas-draw_linux_arm64`, `SHA256SUMS`,
  `gh release create` with those assets (permissions: `contents: write`;
  no third-party release action).

### Layout in the repo
`proxmox/ct/christmas-draw.sh`, `proxmox/install/christmas-draw-install.sh`,
`proxmox/misc/christmas-draw-lib.sh`, `proxmox/misc/christmas-draw-settings`,
`proxmox/misc/christmas-draw-rollback`, `proxmox/misc/christmas-draw.service`,
`proxmox/tests/…` — adapted from wish-list/chomik-dl.

### In the container
- Container defaults: 1 vCPU, 512 MB RAM, 2 GB disk, unprivileged, Debian 13.
- System user `christmas-draw` (nologin).
- Binary `/opt/christmas-draw/christmas-draw`; installed version in
  `/opt/christmas-draw_version.txt`.
- Config `/etc/christmas-draw/config.yaml` (root:christmas-draw 640);
  `/etc/christmas-draw/christmas-draw.env` (root:christmas-draw 640) holding
  `CHRISTMAS_DRAW_SMS_TOKEN` when set (the token never goes into config.yaml).
- Data `/var/lib/christmas-draw/` (christmas-draw:christmas-draw 750):
  `christmas-draw.db`, `dry-run.log`, `backups/`.
- Unit `christmas-draw.service`: `ExecStart=/opt/christmas-draw/christmas-draw serve
  -config /etc/christmas-draw/config.yaml -db /var/lib/christmas-draw/christmas-draw.db`,
  `User=christmas-draw`, `EnvironmentFile=-…/christmas-draw.env`,
  `Restart=on-failure`, generous `TimeoutStopSec` so an in-flight SMS batch
  finishes on shutdown, **`StandardOutput=null`** (stdout carries only the
  admin-link line; logs are on stderr and still reach the journal).
- Admin link: after first start, `christmas-draw admin-link` (run as the app
  user) → `/root/christmas-draw.creds`; rewritten whenever `base_url` changes
  via settings.

### Install prompts (whiptail, `read` fallback, defaults when unattended)
`base_url` (default `http://<container-IP>:8080`), `language` (en/pl),
`default_country_code` (default `+48`), `organiser_phone` (optional),
gsmservice token (optional, password box). The installer fetches
`config.example.yaml` from the installed release tag and sets those keys;
`dry_run` stays `true`. The end message says the sample people must be
replaced (`christmas-draw-settings`) before going live.

### Update
`update` → ct `update_script` → lib `cdr_update`: latest release via GitHub
API; if not newer, say so and stop. Otherwise download + verify checksum
first (abort before touching anything on failure), stop service, back up to
`/var/lib/christmas-draw/backups/<UTC timestamp>-<old version>/` (old binary,
DB via `sqlite3 .backup`, `config.yaml`), swap binary, start, poll `/healthz`.
On failure: restore binary + DB from that backup, start, report. Keep last 3
backups.

### Rollback
`christmas-draw-rollback [--with-data]` uses the newest backup. Before changing
anything it makes a fresh backup of the current state (so a rollback can be
undone by rolling back again). Binary-only by default; `--with-data` per Goals.
Health check afterwards; on failure it restores what it just replaced.

### Settings
`christmas-draw-settings` (whiptail menu): Edit config (`$EDITOR`, default
nano, on a temp copy → `check` → if OK install and restart, else show the
problems and offer re-edit or discard); Set/clear SMS token; Show admin link.

### Testing
shellcheck; a harness adapted from wish-list (`debian:13` container, stubbed
engine functions and `systemctl`, a local fake release served from the test)
covering install, `/healthz`, settings edit validation, update, automatic
rollback on a broken binary, manual rollback with and without data. The
harness needs Docker features blocked in the dev sandbox, so it runs in CI.
Real-Proxmox run is the user's.

### README
"Proxmox" section: the one-liner, what it asks, where things live, `update`,
`christmas-draw-settings`, `christmas-draw-rollback` (and the `--with-data`
warning), how to cut a release (`git tag vX.Y.Z && git push --tags`).

## Calls made by Claude (user to confirm)

- Container 1 vCPU / 512 MB / 2 GB (Go binary, SQLite; far below wish-list).
- SMS token kept in the env file, not `config.yaml`.
- `StandardOutput=null` to keep the admin link out of the journal (no app
  change needed).
- Rollback backs up current state first, making it reversible.
- No release yet → install fails with a clear "tag a release first" message.

## Left to the builder

Prompt wording, whiptail layout, version comparison (semver via `sort -V`),
harness details, how keys in `config.example.yaml` are set (values validated:
no quotes or newlines).
