# AGENTS.md — Docker Socket Proxy (Home Assistant Add-on)

> File intended for AI coding agents. Read this first before modifying anything in this repository.

---

## Project Overview

This repository is a **Home Assistant Add-on** (not a standalone application). It packages a filtered, read-only Docker socket proxy for Home Assistant OS (HAOS), allowing remote tools like Dozzle to monitor HAOS containers without exposing the full Docker socket.

The add-on is based on the [LinuxServer docker-socket-proxy](https://github.com/linuxserver/docker-socket-proxy) approach, adapted to Home Assistant OS conventions. It runs an HAProxy instance inside an Alpine Linux container. HAProxy acts as a reverse proxy to the host's Docker Unix socket, with per-endpoint ACL rules that allow or deny API paths based on user-configurable toggles.

- **Repository URL:** https://github.com/fergus/haos-docker-socket-proxy
- **Add-on slug:** `socket-proxy`
- **License:** GPL-3.0-or-later
- **Current version:** 1.4.11
- **Supported architectures:** `amd64`, `aarch64`

---

## Technology Stack

| Layer | Technology |
|-------|------------|
| Base image | `ghcr.io/home-assistant/{amd64,aarch64}-base:3.24` (Alpine Linux) |
| Proxy | HAProxy 3.4 branch, patch floats (tested: 3.4.10-r0) |
| Service supervision | s6-overlay (provided by HA base image) |
| Shell helpers | `bashio` (Home Assistant bash helper library) |
| Config / metadata | YAML (`config.yaml`, `build.yaml`, `translations/en.yaml`) |
| CI/CD | GitHub Actions |
| Linting | pre-commit (yamllint, shellcheck, hadolint, trailing-whitespace, etc.) |

There is **no** `package.json`, `pyproject.toml`, `Cargo.toml`, `go.mod`, or similar language-specific package manifest. All runtime dependencies are installed via Alpine `apk` in the Dockerfile.

---

## Directory Structure

```
.
├── .github/workflows/ci.yaml       # GitHub Actions CI pipeline
├── .pre-commit-config.yaml         # pre-commit hooks configuration
├── .yamllint.yaml                  # yamllint rules
├── Makefile                        # Developer convenience targets
├── README.md                       # Human-facing repository README
├── docs/plans/                     # Plans for unshipped work (see Plans below)
├── repository.yaml                 # HA add-on repository metadata
├── socket-proxy/                   # Add-on directory (single add-on in this repo)
│   ├── CHANGELOG.md                # Version history
│   ├── DOCS.md                     # Add-on documentation (shown in HA UI)
│   ├── Dockerfile                  # Container build — installs haproxy
│   ├── apparmor.txt                # AppArmor profile (enforce mode)
│   ├── README.md                   # Store-facing README
│   ├── build.yaml                  # Multi-arch base image pins + OCI labels
│   ├── config.yaml                 # Add-on manifest: options, schema, ports, permissions
│   ├── icon.png / icon.svg / logo.png
│   ├── translations/
│   │   └── en.yaml                 # UI labels + descriptions for each config option
│   └── rootfs/                     # Files copied into container root (see Dockerfile: COPY rootfs /)
│       ├── templates/haproxy.cfg   # HAProxy config template with @@placeholders@@
│       └── etc/services.d/socket-proxy/
│           ├── finish              # s6 finish script (execlineb)
│           └── run                 # s6 run script (bash) — main entrypoint
└── tests/
    └── test_addon.sh               # Comprehensive bash test suite
```

---

## Runtime Architecture

1. **Container startup:** The Home Assistant Supervisor starts the container with `docker_api: true` in `config.yaml`, which mounts the host Docker socket into the container.
2. **s6 service supervision:** The HA base image uses s6-overlay. The `run` script at `/etc/services.d/socket-proxy/run` is executed automatically.
3. **Configuration phase (`run` script):**
   - Reads user options via `bashio::config`.
   - Converts boolean toggles to `0`/`1` environment variables.
   - Validates `ALLOWED_CIDRS` entries with `is_valid_cidr`. Invalid entries are skipped with a warning; if the list is non-empty but no entry is valid, the script exits non-zero (fail closed).
   - Renders `/templates/haproxy.cfg` into `/run/haproxy/haproxy.cfg` by substituting `@@BIND_PROTO@@`, `@@ALLOWED_SRC_ACL@@`, and `@@ALLOWED_SRC_REJECT@@`.
   - Writes valid CIDRs to `/run/haproxy/allowed_ips.acl`.
4. **Proxy runtime:** `exec haproxy -f /run/haproxy/haproxy.cfg -W -db`
   - **Frontend (`proxy`):** Listens on the configured port. Applies source-IP ACLs, then allows/denies Docker API paths based on env-driven boolean checks (`env(CONTAINERS) -m bool`, etc.). Only `GET` is permitted unless `POST` or a specific write toggle is enabled.
   - **Backend (`docker`):** Forwards allowed requests to `$SOCKET_PATH` (the host Docker socket).
5. **Finish script:** If the service exits with a non-zero, non-256 code, s6 shuts down the entire container supervision tree.

**Important:** The add-on requires **Protection mode to be disabled** in the Home Assistant UI. Without this, the Docker socket is not mounted and the add-on fails to start.

---

## Build and Test Commands

All development commands are wrapped in the `Makefile`:

```bash
make setup    # Install pre-commit and register git hooks
make lint     # Run all pre-commit hooks on all files
make test     # Run tests/test_addon.sh
make build    # Docker build the add-on image locally
make all      # lint + test + build (default target)
make clean    # Remove local test image
```

### Prerequisites

- Python 3 (for YAML validation and config consistency checks in the test suite)
- Docker (for the Docker build test)
- `pre-commit` (Python package, installed via `make setup`)
- Optional but recommended: `shellcheck`, `hadolint` (the test suite skips their checks if missing)

---

## Code Style Guidelines

### Licensing

Every source file **must** begin with the project banner and SPDX identifier:

```
# Docker Socket Proxy - Home Assistant add-on
# Copyright (C) 2025 Fergus Stevens
#
# SPDX-License-Identifier: GPL-3.0-or-later
```

### Shell Scripts

- `run` script: `#!/usr/bin/with-contenv bashio` (not plain `#!/bin/bash`). This is required to access `bashio` helpers and s6 environment.
- `finish` script: `#!/usr/bin/execlineb -S1` — this is execlineb, not bash. Do not change this.
- Follow `shellcheck` severity=warning rules.
- In the `run` script, always add `# shellcheck shell=bash` after the shebang.

### YAML

- Document-start (`---`) is **disabled** per `.yamllint.yaml`.
- Line length warning at 200 chars.
- `truthy.check-keys: false` allows `on:` in GitHub Actions workflow keys.

### Dockerfile

- Pin HAProxy to its branch, not an exact package: `apk add --no-cache haproxy~=3.4`. Alpine keeps only the newest patch, so an exact `-rN` pin breaks every shipped version as soon as Alpine moves on (issue #25). The `# HAProxy tested:` comment above that line records the patch CI last built; the weekly update job bumps it and releases, which rebuilds existing installs with the new patch.
- `BUILD_FROM` is passed as a build arg (set by the Home Assistant builder or CI).

---

## Testing Strategy

The test suite (`tests/test_addon.sh`) is a single bash script with no external test framework. It runs several sections:

1. **Structural checks:** Verifies that required files exist and that `run`/`finish` are executable.
2. **YAML validity:** Uses Python `PyYAML` to parse `config.yaml`, `build.yaml`, `translations/en.yaml`, and `repository.yaml`.
3. **ShellCheck:** Runs `shellcheck --severity=warning --shell=bash` on the `run` script.
4. **Hadolint:** Lints the `Dockerfile`.
5. **AppArmor profile:** `apparmor.txt` has exactly one top-level `profile` line, and it compiles with `apparmor_parser -Q -K` (compile only, nothing is loaded). The test skips that check when the host has no parser.
6. **Config consistency (Python-driven):**
   - Every option in `config.yaml`'s `options` block has a translation in `translations/en.yaml`.
   - Every option has a matching `schema` entry in `config.yaml`.
   - Every `bool` schema option is referenced in the `run` script (prevents stale toggles).
   - Architectures in `config.yaml` match architectures in `build.yaml`.
   - Version follows strict semver (`X.Y.Z`).
7. **Documentation sync:** `ADDON_VERSION` in `run` and the newest `CHANGELOG.md` section must equal `config.yaml`'s version, every option must appear in `DOCS.md`, AGENTS.md's current version and HAProxy tested version must match `config.yaml` and the Dockerfile, and the Dockerfile must install HAProxy by branch (`haproxy~=X.Y`, never an exact `haproxy=` pin) with the tested version inside that branch. A version bump or dependency update therefore has to touch AGENTS.md too.
8. **CIDR validation:** Unit-tests the `is_valid_cidr` function extracted from the `run` script against valid and invalid IPv4/IPv6 addresses and CIDRs.
9. **Template rendering:** Renders `haproxy.cfg` with sed substitutions and asserts presence/absence of ACL lines for empty vs. non-empty allowlists.
10. **Docker build:** Builds the image locally as `socket-proxy-test`.
11. **ACL behaviour:** Runs `tests/acl_harness.sh` inside `socket-proxy-test`, so the shipped HAProxy and template are tested. A second HAProxy frontend on the backend Unix socket stands in for the Docker daemon, and each request is asserted as `200` (reached backend), `403` (denied) or `000` (rejected by the allowlist). Rows labelled `INT-96 characterisation` lock in current behaviour that INT-96 may change; update them when it lands. A separate check asserts the harness's `TOGGLES` list covers every `bool` option, so adding a toggle means adding it there too.
12. **Allowlist read:** Runs `read_allowed_cidrs` from the `run` script against the real bashio in `socket-proxy-test`, with only the Supervisor options call stubbed. It guards a fail-open bug: bashio prints arrays without a trailing newline, so a bare `while read` dropped the last entry, and a one-entry allowlist read as empty. A stale local base image can carry an older bashio, so `docker pull` the base if this section fails for no clear reason.
13. **Fatal start halts the container:** Runs `socket-proxy-test` with no Supervisor, so `run` fails. The test asserts the container exits non-zero within 60s, which proves `finish` halts it instead of s6 restarting `run` in a loop.

The script reports `PASS`/`FAIL`/`SKIP` counts and exits non-zero if any test fails.

---

## Security Considerations

- **Privileged access:** The add-on sets `docker_api: true` in `config.yaml`, which mounts the host Docker socket read-only at `/run/docker.sock`. This requires Protection mode to be disabled in the HA UI. The add-on requests no device or hardware access.
- **Read-only by default:** Only `GET` requests are allowed. Write operations require explicit opt-in via `POST` or granular toggles (`ALLOW_START`, `ALLOW_STOP`, `ALLOW_RESTARTS`, `ALLOW_PAUSE`, `ALLOW_UNPAUSE`).
- **Source-IP filtering:** `ALLOWED_CIDRS` rejects connections at the TCP layer before any API processing. Empty list = allow all.
- **Dual-stack matching:** When `DISABLE_IPV6` is off, HAProxy sees IPv4 clients as IPv4-mapped IPv6 (`::ffff:...`). Plain IPv4 CIDRs **still match**: HAProxy compares an IPv4 pattern against an IPv6 source as IPv4 when the source is `::ffff:IPV4`, `::IPV4` or `2002:IPV4::` (HAProxy manual 7.1.6; verified on 3.4.4 with `bind ipv6@`). The 6to4 case means an IPv4 entry also admits a matching `2002::` client. Earlier docs claimed plain IPv4 CIDRs would not match; that was wrong. The `DISABLE_IPV6: true` default stays, but not for this reason.
- **AppArmor:** `apparmor.txt` has an outer profile for s6, bashio and the `run` script, and a tight `haproxy` child profile that HAProxy switches into on exec. It ships in enforce mode after a complain-mode soak on HAOS; to debug a denial, add `complain` back to both `flags=(...)` lines and reinstall. The Supervisor loads the profile only on install or update, renames it to the add-on slug, and rejects a file unless exactly one line matches `^profile ` (so child profiles must be indented). Denies show up in the host audit log, not the add-on log.
- **No authentication:** The proxy does not implement TLS or HTTP authentication. Security relies on network segmentation and source-IP restrictions.

---

## Development Conventions

### Adding a New API Endpoint Toggle

If a new Docker API endpoint needs to be exposed, you must update **all** of the following to keep the test suite passing:

1. `socket-proxy/config.yaml`:
   - Add the option to `options:` with a default (`true` or `false`).
   - Add the matching type to `schema:` (usually `bool`).
2. `socket-proxy/translations/en.yaml`:
   - Add a `configuration.<OPTION>` entry with `name:` and `description:`.
3. `socket-proxy/rootfs/etc/services.d/socket-proxy/run`:
   - Read the option with `bashio::config` (or `bashio::config.true` for booleans).
   - Export the environment variable.
   - Add the variable to the `ENABLED` loop or relevant write-ops logic.
4. `socket-proxy/rootfs/templates/haproxy.cfg`:
   - Add an `http-request allow` rule for the new endpoint, gated on the env variable.

### Version Bumping

When releasing, update **both**:

- `socket-proxy/config.yaml` — `version:` field
- `socket-proxy/rootfs/etc/services.d/socket-proxy/run` — `ADDON_VERSION` variable

Then prepend a new section to `socket-proxy/CHANGELOG.md`.

### Plans

`docs/plans/` holds plans for work that has not shipped yet. When a plan's work ships, delete the plan in the same change or the release after it; git history is the archive. Do not keep completed plans, because they drift from the code and later readers take them as current.

### Dependency Pinning

All runtime and tooling dependencies are pinned:

- HAProxy branch and tested patch in `Dockerfile`
- Base image tags in `build.yaml` (per architecture)
- Upstream LinuxServer reference in `build.yaml` comment and `run` script's `UPSTREAM_PIN`
- pre-commit hook revisions in `.pre-commit-config.yaml`
- GitHub Actions versions in `.github/workflows/ci.yaml`

There is a project skill at `.claude/skills/fs-update/SKILL.md` that documents the full workflow for checking and updating these pins.

---

## CI/CD

The GitHub Actions workflow (`.github/workflows/ci.yaml`) runs three sequential jobs:

1. **lint** — `pre-commit run --all-files`
2. **test** — `./tests/test_addon.sh` (requires `pyyaml`)
3. **build** — `docker build` for each architecture (matrix of `amd64` and `aarch64`), with the base image tags pinned in `build.yaml`

All jobs run on `ubuntu-latest` except the aarch64 build, which uses the native `ubuntu-24.04-arm` runner. The workflow triggers on pushes and pull requests to `main`.

A separate weekly workflow (`.github/workflows/update-deps.yaml`) runs `scripts/check-updates.sh` and `scripts/apply-updates.sh`, then `scripts/open-update-pr.sh`. That script keeps one update PR: it force-pushes the fixed branch `chore/update-deps` from `main` and edits the open PR in place, so commits added by hand to that branch are overwritten on the next run. `GITHUB_TOKEN` cannot push workflow files, so GitHub Actions pins are left to Dependabot (`.github/dependabot.yml`), which opens its own PRs. Those PRs do not bump the add-on version, because a CI-only change ships nothing to users. A base image bump still has to edit the `ci.yaml` build matrix. The bot discards that edit, and `open-update-pr.sh` lists it in the PR body as a manual step.

---

## Common Pitfalls

- **Do not** change the `finish` script to bash — it is execlineb and runs under s6. It targets s6-overlay v3: use `eltest` (not the removed `s6-test`) and `/run/s6/basedir/bin/halt` (not `/var/run/s6/services`).
- **Do not** forget to add new `bool` options to the `run` script; the test suite will fail them as "unreferenced".
- **Do not** use `git add -A` when committing version bumps or dependency updates. Stage files explicitly (see the `fs-update` skill).
- **Do not** assume `python3` or `docker` are available in all environments — the test suite gracefully skips checks when tools are missing.
