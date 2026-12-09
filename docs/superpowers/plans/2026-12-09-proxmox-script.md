# Proxmox Community-Style Install Script Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One command on a Proxmox host creates a Debian 13 LXC running christmas-draw from a GitHub Release, with `update`, `christmas-draw-settings` and `christmas-draw-rollback` inside the container.

**Architecture:** Two small app additions (`version` command, `/healthz`), a tag-triggered release workflow that publishes static binaries, and a `proxmox/` tree (ct + install scripts on the pinned community-scripts engine, a shell lib holding all logic, settings/rollback commands, a systemd unit) adapted from `/workspace/chomik-dl/proxmox` and `/workspace/wish-list/proxmox`. Tests: Go tests, shellcheck, and a container harness that runs the real install script in `debian:13` with engine functions and `systemctl` stubbed and a fake release served over `file://`.

**Tech Stack:** Go 1.26.8 (no cgo), bash, whiptail, systemd, GitHub Actions, Docker (tests only).

**Spec:** `docs/superpowers/specs/2026-12-09-proxmox-script-design.md`

## Global Constraints

- Engine pin: `https://raw.githubusercontent.com/community-scripts/core/665635b6aff5cf1486400d47e6c5aa38f9ba333d`; scripts base default `https://raw.githubusercontent.com/butthe4d/christmas-draw/main/proxmox`; both overridable by env exactly as in `/workspace/chomik-dl/proxmox/ct/chomik-dl.sh:1-26`.
- `SCRIPT_SLUG=butthe4d-christmas-draw`, `REPO_SLUG=butthe4d/christmas-draw`, `APP="christmas-draw"`, `var_tags=christmas-draw`.
- Container defaults: `var_cpu=1`, `var_ram=512`, `var_disk=2`, `var_os=debian`, `var_version=13`, `var_unprivileged=1`.
- Paths: binary `/opt/christmas-draw/christmas-draw`; version `/opt/christmas-draw_version.txt`; config `/etc/christmas-draw/config.yaml` and env `/etc/christmas-draw/christmas-draw.env` (both `root:christmas-draw 640`); data `/var/lib/christmas-draw` (`christmas-draw:christmas-draw 750`) with `christmas-draw.db`, `dry-run.log`, `backups/`; creds `/root/christmas-draw.creds` (600); lib `/usr/local/lib/christmas-draw/christmas-draw-lib.sh`.
- System user/group `christmas-draw`, nologin. Port 8080.
- Release assets: `christmas-draw_linux_amd64`, `christmas-draw_linux_arm64`, `SHA256SUMS` (sha256sum format). Tags `vX.Y.Z`.
- Repo is public: no GitHub token handling anywhere.
- Never print or log the admin token or SMS token, except the admin link to a live terminal at the end of install (like chomik-dl). Unit uses `StandardOutput=null`.
- Lib function prefix `cdr_` (private helpers `_cdr_`). Shell: `#!/usr/bin/env bash`, quote all variables, shellcheck `-x -S warning` clean.
- CLAUDE.md: no user-visible literals in Go code; any CLI text goes in both `en.json` and `pl.json`.
- Keep the last 3 backups.

## Review Focus

1. **Update while an SMS batch is sending** — stopping the service must let the batch finish (`TimeoutStopSec=120`, `KillMode=mixed`); test: unit file contains both (Task 3).
2. **Download fails or checksum mismatches** — nothing on disk changes, service keeps running on the old version; test `update: bad checksum leaves old binary running` (Task 4).
3. **Rollback with no backup** — clear message, exit 1, nothing touched; test `rollback: no backup` (Task 4).
4. **Settings edit producing an invalid config** — live config untouched, service not restarted; test `settings: invalid config is not applied` (Task 5).
5. **Re-running the install on an existing container** — config, env, DB and creds preserved, not overwritten with sample data; test `install: re-run keeps config and db` (Task 3).

---

### Task 1: `version` command and `/healthz`

**Files:**
- Modify: `cmd/christmas-draw/main.go` (command switch ~line 50, dispatch ~line 77)
- Modify: `internal/web/server.go:46` (route list)
- Modify: `internal/locale/locales/en.json`, `pl.json` (`cli.usage` gains `version`)
- Test: `cmd/christmas-draw/main_test.go`, `internal/web/person_test.go` (or a new `health_test.go`)

**Interfaces:**
- Produces: `var version = "dev"` in package `main` (set by `-ldflags "-X main.version=vX.Y.Z"`); `christmas-draw version` prints `version` + `\n` to stdout, exit 0, touches no files. `GET /healthz` → 200, body `ok\n`, `Content-Type: text/plain; charset=utf-8`.

- [ ] **Step 1: Write failing tests**

```go
func TestVersion(t *testing.T) {
	var out, errb bytes.Buffer
	if code := run([]string{"version"}, nil, &out, &errb); code != 0 {
		t.Fatalf("exit %d: %s", code, errb.String())
	}
	if out.String() != "dev\n" { t.Fatalf("got %q", out.String()) }
}
```
```go
func TestHealthz(t *testing.T) {
	// build the server like the other web tests, then:
	// GET /healthz → 200, body "ok\n"; POST /healthz → not 200.
}
```

- [ ] **Step 2: Run, expect FAIL** — `go test ./cmd/christmas-draw ./internal/web -run 'TestVersion|TestHealthz' -v`
- [ ] **Step 3: Implement** — add `"version"` to the accepted commands, return before flag parsing; register `mux.HandleFunc("GET /healthz", …)` before the `/` catch-all. Update `cli.usage` in both locale files.
- [ ] **Step 4: Run all** — `go vet ./... && go test ./... -race` → PASS
- [ ] **Step 5: Commit** — `feat: version command and /healthz`

### Task 2: CI and release workflows

**Files:**
- Create: `.github/workflows/ci.yml`, `.github/workflows/release.yml`

**Interfaces:**
- Consumes: `main.version` (Task 1); `proxmox/tests/run-container-tests.sh` (Task 6 — add its job then; until then CI has `test` and `shellcheck` only).
- Produces: Release with the three assets named in Global Constraints.

- [ ] **Step 1: `ci.yml`** — on push (all branches) and PR, `permissions: contents: read`. Jobs: `test` (`actions/setup-go@v6` with `go-version-file: go.mod`; `go vet ./...`; `go test ./... -race`), `shellcheck` (same as `/workspace/wish-list/.github/workflows/ci.yml` shellcheck job; skip silently when `proxmox/` has no files yet).
- [ ] **Step 2: `release.yml`** — on push tags `v*`, `permissions: contents: write`. Steps: checkout, setup-go, `go test ./...`, then for `arch in amd64 arm64`: `CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -ldflags "-s -w -X main.version=${GITHUB_REF_NAME}" -o dist/christmas-draw_linux_$arch ./cmd/christmas-draw`; `(cd dist && sha256sum christmas-draw_linux_* > SHA256SUMS)`; `gh release create "$GITHUB_REF_NAME" dist/* --title "$GITHUB_REF_NAME" --generate-notes` with `GH_TOKEN: ${{ github.token }}`.
- [ ] **Step 3: Verify locally** — run the build loop and `sha256sum -c` in a scratch dir; `./dist/christmas-draw_linux_amd64 version` prints the given tag. If `actionlint` is available, run it on both files.
- [ ] **Step 4: Commit** — `ci: tests, shellcheck and tagged releases`

### Task 3: Install path — lib core, unit, install and ct scripts, harness

**Files:**
- Create: `proxmox/ct/christmas-draw.sh`, `proxmox/install/christmas-draw-install.sh`, `proxmox/misc/christmas-draw-lib.sh`, `proxmox/misc/christmas-draw.service`
- Create: `proxmox/tests/run-container-tests.sh`, `proxmox/tests/container-tests.sh`, `proxmox/tests/stub-functions.sh`, `proxmox/tests/stubs/systemctl`, `proxmox/tests/stubs/journalctl`, `proxmox/tests/make-fake-release.sh`

**Interfaces:**
- Consumes: Task 1 binary (`version`, `/healthz`, `admin-link`, `check`).
- Produces (lib, all used by Tasks 4–5):
  - Overridable env: `CDR_API_URL` (default `https://api.github.com/repos/butthe4d/christmas-draw`), `CDR_DOWNLOAD_URL` (default `https://github.com/butthe4d/christmas-draw/releases/download`), `CDR_RAW_URL` (default `https://raw.githubusercontent.com/butthe4d/christmas-draw`), `CDR_SCRIPTS_URL` (= `COMMUNITY_SCRIPTS_URL`), `CDR_SOURCE_DIR` (local checkout, for helpers). All may be `file://` URLs.
  - `cdr_arch` → `amd64|arm64`, exit 1 otherwise (from `dpkg --print-architecture`).
  - `cdr_latest_version` → prints `tag_name` of `$CDR_API_URL/releases/latest`; exit 2 when there is no release (404), 1 on other failures.
  - `cdr_fetch_release <tag> <dir>` → downloads binary for `cdr_arch` + `SHA256SUMS` into `<dir>`, verifies, `chmod 755`; exit 1 on any failure (nothing outside `<dir>` touched).
  - `cdr_installed_version` → contents of the version file or empty.
  - `cdr_health [seconds]` → polls `http://127.0.0.1:8080/healthz`, default 30 s.
  - `cdr_service start|stop|restart` → systemctl wrapper.
  - `cdr_write_creds` → runs `admin-link` as the app user with the live config/db, writes `Admin link: <url>` to the creds file (600). Never echoes the link.
  - `cdr_set_config_key <key> <value> [file]` → replaces a top-level `key:` line in YAML with `key: "<value>"`; rejects values containing `"`, `\`, or newlines (exit 1).
  - `cdr_collect_settings` → prompts (whiptail when a TTY, `read` fallback, defaults when unattended — adapt `cd_answer_source`/`cd_ask_input`/`cd_ask_yesno`/`cd_is_unattended`/`cd_container_ip` from `/workspace/chomik-dl/proxmox/misc/chomik-dl-lib.sh`) for base_url (default `http://<IP>:8080`, must match `^https?://`), language (`en|pl`, default `en`), default_country_code (default `+48`, `^\+[0-9]{1,4}$`), organiser_phone (optional), SMS token (optional, password box). Exports `CDR_ANSWER_*` variables. Unattended answers may come from env `var_base_url`, `var_language`, `var_country_code`, `var_organiser_phone`, `var_sms_token`.
  - `cdr_write_update_entrypoint` → `/usr/bin/update` running our ct script's update (adapt `cd_write_update_entrypoint`).
- Unit `christmas-draw.service`: `User/Group=christmas-draw`, `EnvironmentFile=-/etc/christmas-draw/christmas-draw.env`, `ExecStart=/opt/christmas-draw/christmas-draw serve -config /etc/christmas-draw/config.yaml -db /var/lib/christmas-draw/christmas-draw.db -addr :8080`, `WorkingDirectory=/var/lib/christmas-draw`, `Restart=on-failure`, `TimeoutStopSec=120`, `KillMode=mixed`, `StandardOutput=null`, `NoNewPrivileges=yes`, `ProtectSystem=strict`, `ReadWritePaths=/var/lib/christmas-draw`, `WantedBy=multi-user.target`.
- Install script flow: engine preamble (as `/workspace/chomik-dl/proxmox/install/chomik-dl-install.sh:1-12`) → apt `curl ca-certificates sqlite3 whiptail nano jq` → fetch helpers (`fetch_misc` pattern) → create user/dirs → resolve version (`CDR_VERSION` env or `cdr_latest_version`; exit 2 → `msg_error "No release of christmas-draw yet: tag one (git tag vX.Y.Z && git push --tags) and run again."`) → `cdr_fetch_release` → install binary + version file → **only if `/etc/christmas-draw/config.yaml` is absent**: download `config.example.yaml` from `$CDR_RAW_URL/<tag>/config.example.yaml`, `cdr_collect_settings`, set keys, keep `dry_run: true`; write env file only if absent and a token was given → `check` must pass → enable/start → `cdr_health` → `cdr_write_creds` → `motd_ssh`, `customize`, `cdr_write_update_entrypoint`, `cleanup_lxc` → end message (admin link on live terminal only; "replace the sample people with: christmas-draw-settings"; dry-run is on).
- ct script: copy chomik-dl's ct shape; `update_script` sources the lib and calls `cdr_update` (Task 4; until then a stub that says "not implemented" is acceptable only within this task's commit). End message: URL, `pct exec ${CTID} -- cat /root/christmas-draw.creds`, settings and rollback commands.

- [ ] **Step 1: Harness first** — adapt `/workspace/chomik-dl/proxmox/tests/{run-container-tests.sh,stub-functions.sh,stubs/*}`: one `debian:13` container (drop the systemd-PID-1 part), repo at `/repo` read-only. `make-fake-release.sh <tag> <outdir>` builds the binary with that tag (`CGO_ENABLED=0 go build -ldflags "-X main.version=<tag>"`) on the host, writes `<outdir>/download/<tag>/{christmas-draw_linux_amd64,SHA256SUMS}`, `<outdir>/api/releases/latest` (`{"tag_name":"<tag>"}`) and `<outdir>/raw/<tag>/config.example.yaml`. The `systemctl` stub must actually start/stop the binary in the background (as the wish-list stub does) so `/healthz` answers.
- [ ] **Step 2: Write `container-tests.sh` checks** (they fail: no scripts yet):
  - `install: binary reports v0.0.1`, version file = `v0.0.1`
  - `install: /healthz answers ok`
  - `install: config has the answered base_url and dry_run: true`
  - `install: config and env are root:christmas-draw 640`, data dir `christmas-draw:christmas-draw 750`, creds 600 and contains `Admin link: http`
  - `install: admin token not in journal stub log, stub-std log or stdout capture` (`not_in` with the token from creds)
  - `install: SMS token only in env file` (install with `var_sms_token=tok-secret-123`; `not_in` config.yaml, logs)
  - `install: re-run keeps config and db` (edit config marker + add a row via the app; re-run install; both survive)
  - `install: no release → exit non-zero with "No release" message` (API URL pointing at a missing file)
  - `unit: has StandardOutput=null, TimeoutStopSec=120, KillMode=mixed`
- [ ] **Step 3: Run, expect FAIL** — `bash proxmox/tests/run-container-tests.sh`
- [ ] **Step 4: Implement** lib core, unit, install, ct script to the interfaces above.
- [ ] **Step 5: Run harness + shellcheck** — `bash proxmox/tests/run-container-tests.sh` → all PASS; `shellcheck -x -S warning $(git ls-files 'proxmox/*' | grep -v '\.service$')` → clean. If docker in this environment blocks the container (AppArmor), set `CD_DOCKER_RUN_OPTS` as documented in the harness; if it still cannot run, say so and rely on CI.
- [ ] **Step 6: Commit** — `feat(proxmox): community-style install script`

### Task 4: Update, automatic restore, backups, rollback

**Files:**
- Modify: `proxmox/misc/christmas-draw-lib.sh`, `proxmox/ct/christmas-draw.sh` (`update_script`), `proxmox/install/christmas-draw-install.sh` (install `christmas-draw-rollback` to `/usr/local/bin`)
- Create: `proxmox/misc/christmas-draw-rollback`, `proxmox/tests/test-update.sh` (run by the harness after `container-tests.sh`)

**Interfaces:**
- Consumes: Task 3 lib functions.
- Produces:
  - `cdr_backup` → stops nothing itself; expects service stopped; creates `/var/lib/christmas-draw/backups/<UTC %Y%m%dT%H%M%SZ>-<version>/` with `christmas-draw` (binary), `christmas-draw.db` (`sqlite3 <db> ".backup '<dest>'"`, skipped if no DB), `config.yaml`, `version`; owned root, mode 700 dir; prints the dir path. Then `cdr_prune_backups 3`.
  - `cdr_latest_backup` → newest backup dir path, exit 1 if none.
  - `cdr_update` → under a lock (adapt `cd_with_lock`, `cd_shielded`): latest vs installed (`sort -V`; equal or older → "christmas-draw <v> is up to date", exit 0); `cdr_fetch_release` into a temp dir **before** stopping anything; stop; `cdr_backup`; swap binary (`install -m 755` then `mv` for atomicity); update version file; start; `cdr_health`; on failure restore binary + DB + version from that backup, start, `msg_error`, exit 1. Refreshes lib/helpers from the new tag's `proxmox/misc` (adapt `_cd_refresh_helpers`).
  - `christmas-draw-rollback [--with-data] [--yes]`: no backup → "No backup to roll back to." exit 1. Otherwise: show backup date + version; `--with-data` shows the warning text (everything since <date> is lost, including records of sent greetings and results, which could then be sent again) and requires typing `rollback` unless `--yes`; pick the target with `cdr_latest_backup` first; stop; `cdr_backup` of the current state (this becomes the newest backup, so running rollback again undoes the rollback — spec); restore binary + version (+ DB when `--with-data`) from the target; start; `cdr_health`; on failure restore from the backup just made, start, exit 1.
- [ ] **Step 1: Write `test-update.sh` checks** (fail first):
  - `update: up to date` (latest = installed → exit 0, message, binary untouched)
  - `update: v0.0.1 → v0.0.2` (fake release v0.0.2; binary reports v0.0.2; healthz ok; one backup dir containing old binary and db)
  - `update: bad checksum leaves old binary running` (corrupt SHA256SUMS; exit≠0; still v0.0.2; service still running; no new backup)
  - `update: broken binary is restored` (release v0.0.3 whose binary is a script that exits 1; exit≠0; reports v0.0.2; healthz ok; DB row from before still present)
  - `rollback: binary only keeps data` (add a DB row after updating; rollback; reports v0.0.1; row still there)
  - `rollback: --with-data restores the database` (with `--yes`; row added after the update is gone)
  - `rollback: --with-data without --yes and no TTY refuses` (exit≠0, nothing changed)
  - `rollback: running it again undoes it` (binary back to the version before the rollback)
  - `rollback: no backup` (empty backups dir → exit 1, "No backup to roll back to.")
  - `backups: at most 3 kept`
- [ ] **Step 2: Run, expect FAIL** — harness.
- [ ] **Step 3: Implement** to the interfaces above.
- [ ] **Step 4: Run harness + shellcheck** → all PASS / clean.
- [ ] **Step 5: Commit** — `feat(proxmox): update with automatic restore, manual rollback`

### Task 5: `christmas-draw-settings`

**Files:**
- Create: `proxmox/misc/christmas-draw-settings`
- Modify: install script (install it to `/usr/local/bin`), `proxmox/tests/container-tests.sh`

**Interfaces:**
- Consumes: `cdr_service`, `cdr_health`, `cdr_write_creds`, whiptail helpers.
- Produces: menu with three entries:
  1. **Edit config** — copy live config to a temp file (same dir, 640), `${EDITOR:-nano}`, run `christmas-draw check -config <tmp>`; OK → `install` over the live file, restart, `cdr_health`, rewrite creds if `base_url` changed; problems → show them, offer edit again / discard. Never restarts on a failed check.
  2. **Set or clear SMS token** — password box; empty clears (removes the line); writes env file `CHRISTMAS_DRAW_SMS_TOKEN=<value>` with 640 perms; restart.
  3. **Show admin link** — prints the creds file line.
  Non-interactive subcommands for scripting and tests: `christmas-draw-settings apply <file>` (validate+install+restart as in 1), `set-token` (reads token from stdin), `clear-token`.
- [ ] **Step 1: Add checks to `container-tests.sh`**:
  - `settings: invalid config is not applied` (`apply` a file with 2 people → exit≠0, live config unchanged, no restart recorded by stub)
  - `settings: valid config is applied and service restarted`
  - `settings: base_url change rewrites creds with the same token`
  - `settings: set-token writes env only, clear-token removes it` (token not in any log)
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run harness + shellcheck** → PASS / clean.
- [ ] **Step 5: Commit** — `feat(proxmox): christmas-draw-settings`

### Task 6: CI harness job and README

**Files:**
- Modify: `.github/workflows/ci.yml` (add `container` job: `bash proxmox/tests/run-container-tests.sh`, `timeout-minutes: 30`), `README.md`, `CLAUDE.md` (Commands: container harness, release tagging)

- [ ] **Step 1: README "Proxmox" section** — the one-liner, what it asks, where things live (paths from Global Constraints), dry-run on by default and replacing the sample people, `update`, `christmas-draw-settings`, `christmas-draw-rollback` and the `--with-data` warning, cutting a release (`git tag vX.Y.Z && git push origin vX.Y.Z`), install fails until a release exists.
- [ ] **Step 2: Verify** — `go test ./... -race`, shellcheck clean, harness PASS.
- [ ] **Step 3: Commit** — `docs: Proxmox install, update and rollback`
