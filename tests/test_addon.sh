#!/usr/bin/env bash
#
# Docker Socket Proxy - Home Assistant add-on
# Copyright (C) 2025 Fergus Stevens
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Test suite for HA Docker Socket Proxy add-on
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ADDON_DIR="${REPO_ROOT}/socket-proxy"

PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
skip() { SKIP=$((SKIP + 1)); echo "  SKIP: $1"; }

section() { echo ""; echo "=== $1 ==="; }

# ---------------------------------------------------------------------------
section "Structural checks"
# ---------------------------------------------------------------------------

for f in \
    socket-proxy/config.yaml \
    socket-proxy/build.yaml \
    socket-proxy/Dockerfile \
    socket-proxy/translations/en.yaml \
    socket-proxy/rootfs/etc/services.d/socket-proxy/run \
    socket-proxy/rootfs/etc/services.d/socket-proxy/finish \
    socket-proxy/rootfs/templates/haproxy.cfg \
    socket-proxy/apparmor.txt \
    repository.yaml; do
    if [[ -f "${REPO_ROOT}/${f}" ]]; then
        pass "${f} exists"
    else
        fail "${f} missing"
    fi
done

for f in \
    socket-proxy/rootfs/etc/services.d/socket-proxy/run \
    socket-proxy/rootfs/etc/services.d/socket-proxy/finish; do
    if [[ -x "${REPO_ROOT}/${f}" ]]; then
        pass "${f} is executable"
    else
        fail "${f} is NOT executable"
    fi
done

# ---------------------------------------------------------------------------
section "YAML validity"
# ---------------------------------------------------------------------------

yaml_files=(
    socket-proxy/config.yaml
    socket-proxy/build.yaml
    socket-proxy/translations/en.yaml
    repository.yaml
)

if command -v python3 &>/dev/null; then
    for f in "${yaml_files[@]}"; do
        if python3 -c "import yaml; yaml.safe_load(open('${REPO_ROOT}/${f}'))" 2>/dev/null; then
            pass "${f} is valid YAML"
        else
            fail "${f} is invalid YAML"
        fi
    done
else
    skip "python3 not available — skipping YAML validation"
fi

# ---------------------------------------------------------------------------
section "ShellCheck"
# ---------------------------------------------------------------------------

RUN_SCRIPT="${ADDON_DIR}/rootfs/etc/services.d/socket-proxy/run"
if command -v shellcheck &>/dev/null; then
    if shellcheck --severity=warning --shell=bash "${RUN_SCRIPT}" 2>/dev/null; then
        pass "run script passes shellcheck"
    else
        fail "run script has shellcheck warnings"
    fi
else
    skip "shellcheck not installed"
fi

# ---------------------------------------------------------------------------
section "Hadolint"
# ---------------------------------------------------------------------------

DOCKERFILE="${ADDON_DIR}/Dockerfile"
if command -v hadolint &>/dev/null; then
    if hadolint "${DOCKERFILE}" 2>/dev/null; then
        pass "Dockerfile passes hadolint"
    else
        fail "Dockerfile has hadolint warnings"
    fi
else
    skip "hadolint not installed"
fi

# ---------------------------------------------------------------------------
section "AppArmor profile"
# ---------------------------------------------------------------------------

# The Supervisor (supervisor/utils/apparmor.py) rejects a file unless exactly
# one line matches "^profile ". Child profiles must therefore be indented.
APPARMOR="${ADDON_DIR}/apparmor.txt"
if [[ -f "${APPARMOR}" ]]; then
    top_profiles=$(grep -c '^profile ' "${APPARMOR}" || true)
    if [[ "${top_profiles}" == "1" ]]; then
        pass "apparmor.txt has exactly one top-level profile"
    else
        fail "apparmor.txt has ${top_profiles} top-level profiles (Supervisor needs exactly 1)"
    fi

    # Compile only: -Q skips the kernel load, -K skips the cache. Nothing is
    # loaded. The host's parser and abstractions may differ from HAOS.
    # The port option accepts 1-65535. HAProxy binds it from the haproxy
    # child profile, which does not inherit the outer profile's
    # capabilities, so a port below 1024 needs net_bind_service there.
    if sed -n '/^  profile haproxy /,/^  }/p' "${APPARMOR}" \
        | grep -q '^ *capability net_bind_service,'; then
        pass "haproxy child profile allows binding ports below 1024"
    else
        fail "haproxy child profile lacks capability net_bind_service"
    fi

    if command -v apparmor_parser &>/dev/null && [[ -d /etc/apparmor.d/abstractions ]]; then
        if apparmor_parser -Q -K -I /etc/apparmor.d "${APPARMOR}" 2>/dev/null; then
            pass "apparmor.txt compiles with apparmor_parser"
        else
            fail "apparmor.txt does not compile with apparmor_parser"
        fi
    else
        skip "apparmor_parser or /etc/apparmor.d abstractions not available"
    fi
else
    fail "apparmor.txt missing"
fi

# ---------------------------------------------------------------------------
section "Config consistency"
# ---------------------------------------------------------------------------

if command -v python3 &>/dev/null; then

    # Every option in config.yaml has a translation in en.yaml
    missing_translations=$(python3 -c "
import yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
trans = yaml.safe_load(open('${ADDON_DIR}/translations/en.yaml'))
trans_keys = set(trans.get('configuration', {}).keys())
missing = [k for k in config.get('options', {}) if k not in trans_keys]
if missing:
    print(' '.join(missing))
")
    if [[ -z "${missing_translations}" ]]; then
        pass "all options have translations"
    else
        fail "options missing translations: ${missing_translations}"
    fi

    # Every option has a schema entry
    missing_schema=$(python3 -c "
import yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
options = set(config.get('options', {}).keys())
schema = set(config.get('schema', {}).keys())
missing = options - schema
if missing:
    print(' '.join(sorted(missing)))
")
    if [[ -z "${missing_schema}" ]]; then
        pass "all options have schema entries"
    else
        fail "options missing schema entries: ${missing_schema}"
    fi

    # Every schema expression parses under the Supervisor's own grammar.
    # RE_SCHEMA_ELEMENT is copied verbatim from supervisor/apps/options.py; a
    # malformed expression is accepted by every other check in this repo and
    # only surfaces as a broken config UI after the add-on is installed.
    invalid_schema=$(python3 - "${ADDON_DIR}/config.yaml" <<'PYCODE'
import re
import sys

import yaml

RE_SCHEMA_ELEMENT = re.compile(
    r"^(?:"
    r"|bool"
    r"|email"
    r"|url"
    r"|port"
    r"|device(?:\((?P<filter>subsystem=[a-z]+)\))?"
    r"|str(?:\((?P<s_min>\d+)?,(?P<s_max>\d+)?\))?"
    r"|password(?:\((?P<p_min>\d+)?,(?P<p_max>\d+)?\))?"
    r"|int(?:\((?P<i_min>-?\d+)?,(?P<i_max>-?\d+)?\))?"
    r"|float(?:\((?P<f_min>-?\d*\.?\d+)?,(?P<f_max>-?\d*\.?\d+)?\))?"
    r"|match\((?P<match>.*)\)"
    r"|list\((?P<list>.+)\)"
    r")\??$"
)

bad = []


def walk(key, value):
    if isinstance(value, str):
        if not RE_SCHEMA_ELEMENT.match(value):
            bad.append(f"{key}={value}")
    elif isinstance(value, list):
        for item in value:
            walk(key, item)
    elif isinstance(value, dict):
        for sub_key, sub_value in value.items():
            walk(f"{key}.{sub_key}", sub_value)
    else:
        bad.append(f"{key}={value!r}")


config = yaml.safe_load(open(sys.argv[1]))
for key, value in config.get("schema", {}).items():
    walk(key, value)

if bad:
    print(" ".join(bad))
PYCODE
)
    if [[ -z "${invalid_schema}" ]]; then
        pass "all schema expressions match RE_SCHEMA_ELEMENT"
    else
        fail "invalid schema expressions: ${invalid_schema}"
    fi

    # Every bool option in schema is referenced in the run script
    unreferenced=$(python3 -c "
import yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
run_content = open('${RUN_SCRIPT}').read()
schema = config.get('schema', {})
bool_opts = [k for k, v in schema.items() if v == 'bool']
missing = [k for k in bool_opts if k not in run_content]
if missing:
    print(' '.join(sorted(missing)))
")
    if [[ -z "${unreferenced}" ]]; then
        pass "all bool schema options referenced in run script"
    else
        fail "bool options not in run script: ${unreferenced}"
    fi

    # Architectures match between config.yaml and build.yaml
    arch_mismatch=$(python3 -c "
import yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
build = yaml.safe_load(open('${ADDON_DIR}/build.yaml'))
config_arch = set(config.get('arch', []))
build_arch = set(build.get('build_from', {}).keys())
if config_arch != build_arch:
    print(f'config={sorted(config_arch)} build={sorted(build_arch)}')
")
    if [[ -z "${arch_mismatch}" ]]; then
        pass "architectures match between config.yaml and build.yaml"
    else
        fail "architecture mismatch: ${arch_mismatch}"
    fi

    # Version follows semver format
    version_ok=$(python3 -c "
import yaml, re
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
v = config.get('version', '')
if re.match(r'^\d+\.\d+\.\d+$', v):
    print('ok')
")
    if [[ "${version_ok}" == "ok" ]]; then
        pass "version '$(python3 -c "import yaml; print(yaml.safe_load(open('${ADDON_DIR}/config.yaml')).get('version',''))")' is valid semver"
    else
        fail "version does not match semver format"
    fi

else
    skip "python3 not available — skipping config consistency checks"
fi

# ---------------------------------------------------------------------------
section "Changelog"
# ---------------------------------------------------------------------------

CHANGELOG="${ADDON_DIR}/CHANGELOG.md"

if [[ -f "${CHANGELOG}" ]]; then
    pass "CHANGELOG.md exists"

    if command -v python3 &>/dev/null; then
        changelog_version=$(python3 -c "import yaml; print(yaml.safe_load(open('${ADDON_DIR}/config.yaml')).get('version',''))")

        # The release job in ci.yaml pulls its GitHub release notes from the
        # "## <version>" section matching config.yaml. A missing section means
        # the release ships with a generic placeholder instead of real notes.
        if grep -qxF "## ${changelog_version}" "${CHANGELOG}"; then
            pass "CHANGELOG.md has a section for version ${changelog_version}"
        else
            fail "CHANGELOG.md has no '## ${changelog_version}' section for release notes"
        fi

        # That section must not be empty, for the same reason.
        notes=$(awk -v v="## ${changelog_version}" '
            $0 == v { found = 1; next }
            found && /^## / { exit }
            found { print }
        ' "${CHANGELOG}" | tr -d '[:space:]')
        if [[ -n "${notes}" ]]; then
            pass "CHANGELOG.md section for ${changelog_version} is non-empty"
        else
            fail "CHANGELOG.md section for ${changelog_version} is empty"
        fi
    else
        skip "python3 not available - skipping changelog version check"
    fi
else
    fail "CHANGELOG.md missing"
fi

# ---------------------------------------------------------------------------
section "Documentation sync"
# ---------------------------------------------------------------------------

# Facts that are written down in more than one place must agree. Each check
# prints the problems it finds; an empty result passes.
if command -v python3 &>/dev/null; then

    # ADDON_VERSION in the run script is the version the add-on logs at start.
    # AGENTS.md requires it to move with config.yaml.
    run_version_drift=$(python3 -c "
import re, yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
run = open('${RUN_SCRIPT}').read()
m = re.search(r'^ADDON_VERSION=\"([^\"]*)\"', run, re.M)
found = m.group(1) if m else '<not found>'
if found != str(config['version']):
    print('run has ADDON_VERSION=' + found + ', config.yaml has ' + str(config['version']))
")
    if [[ -z "${run_version_drift}" ]]; then
        pass "ADDON_VERSION in run matches config.yaml version"
    else
        fail "${run_version_drift}"
    fi

    # The release job reads notes from the section matching config.yaml, but a
    # newer section above it would mean a bump that never reached config.yaml.
    changelog_top_drift=$(python3 -c "
import re, yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
top = re.search(r'^## (\S+)', open('${ADDON_DIR}/CHANGELOG.md').read(), re.M)
found = top.group(1) if top else '<none>'
if found != str(config['version']):
    print('newest CHANGELOG.md section is ' + found + ', config.yaml has ' + str(config['version']))
")
    if [[ -z "${changelog_top_drift}" ]]; then
        pass "newest CHANGELOG.md section matches config.yaml version"
    else
        fail "${changelog_top_drift}"
    fi

    # A toggle that users cannot find in DOCS.md is effectively undocumented.
    undocumented=$(python3 -c "
import re, yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
docs = open('${ADDON_DIR}/DOCS.md').read()
missing = [k for k in config.get('options', {}) if not re.search(r'\b' + re.escape(k) + r'\b', docs)]
if missing:
    print(' '.join(missing))
")
    if [[ -z "${undocumented}" ]]; then
        pass "all options are mentioned in DOCS.md"
    else
        fail "options missing from DOCS.md: ${undocumented}"
    fi

    # AGENTS.md is read first by every agent, so stale facts there mislead.
    agents_drift=$(python3 -c "
import re, yaml
config = yaml.safe_load(open('${ADDON_DIR}/config.yaml'))
agents = open('${REPO_ROOT}/AGENTS.md').read()
dockerfile = open('${ADDON_DIR}/Dockerfile').read()
version = str(config['version'])
problems = []
# Exact pins broke installs whenever Alpine replaced the package (issue #25).
branch = re.search(r'apk add [^\n]*\bhaproxy~=(\d+\.\d+)\s', dockerfile + '\n')
tested = re.search(r'# HAProxy tested: (\d+\.\d+\.\d+-r\d+)', dockerfile)
haproxy = tested.group(1) if tested else '<missing>'
if re.search(r'\bhaproxy=', dockerfile):
    problems.append('Dockerfile pins an exact haproxy= version; use haproxy~=X.Y')
if not branch:
    problems.append('Dockerfile does not install haproxy~=X.Y')
if not tested:
    problems.append('Dockerfile has no \"# HAProxy tested: X.Y.Z-rN\" line')
if branch and tested and not haproxy.startswith(branch.group(1) + '.'):
    problems.append('HAProxy tested ' + haproxy + ' is outside branch ' + branch.group(1))
m = re.search(r'\*\*Current version:\*\* (\S+)', agents)
if not m or m.group(1) != version:
    problems.append('AGENTS.md current version is ' + (m.group(1) if m else '<missing>') + ', expected ' + version)
if 'tested: ' + haproxy not in agents:
    problems.append('AGENTS.md does not state HAProxy tested: ' + haproxy)
for m in re.finditer(r'(?:haproxy[ =]\D*?|tested: )(\d+\.\d+\.\d+-r\d+)', agents, re.I):
    if m.group(1) != haproxy:
        problems.append('AGENTS.md mentions HAProxy ' + m.group(1) + ', Dockerfile tested ' + haproxy)
print('; '.join(dict.fromkeys(problems)))
")
    if [[ -z "${agents_drift}" ]]; then
        pass "AGENTS.md version and HAProxy tested version match config.yaml and Dockerfile"
    else
        fail "${agents_drift}"
    fi
else
    skip "python3 not available - skipping documentation sync checks"
fi

# ---------------------------------------------------------------------------
section "Update PR script"
# ---------------------------------------------------------------------------

# scripts/open-update-pr.sh must keep a single update PR: one fixed branch,
# force-pushed, with the open PR edited in place rather than a new one opened.
# Run it in a throwaway clone with a local bare remote and a stub gh.
if command -v git &>/dev/null; then
    upr_tmp=$(mktemp -d)
    git init -q --bare "${upr_tmp}/remote.git"
    git init -q -b main "${upr_tmp}/work"
    (cd "${REPO_ROOT}" && git ls-files -z --cached --others --exclude-standard | xargs -0 cp --parents -t "${upr_tmp}/work")
    (
        cd "${upr_tmp}/work"
        git config user.name test && git config user.email test@example.com
        git add -A && git commit -q -m base
        git remote add origin "${upr_tmp}/remote.git"
        git push -q origin main
    )
    mkdir "${upr_tmp}/bin"
    cat > "${upr_tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${GH_LOG}"
if [[ "$1 $2" == "pr list" ]]; then
    echo "${GH_OPEN_PR:-}"
fi
STUB
    chmod +x "${upr_tmp}/bin/gh"

    upr_run() {  # <new-version> <open-pr-number-or-empty>
        (
            cd "${upr_tmp}/work"
            git checkout -q main
            sed -i "s/^version: .*/version: $1/" socket-proxy/config.yaml
            : > "${upr_tmp}/gh.log"
            PATH="${upr_tmp}/bin:${PATH}" GH_LOG="${upr_tmp}/gh.log" GH_OPEN_PR="$2" \
                PR_BODY="body" ./scripts/open-update-pr.sh >/dev/null 2>&1 || true
            git checkout -q -- . 2>/dev/null || true
        )
    }

    if [[ -x "${REPO_ROOT}/scripts/open-update-pr.sh" ]]; then
        upr_run 9.9.1 ""
        if grep -q '^pr create' "${upr_tmp}/gh.log" && ! grep -q '^pr edit' "${upr_tmp}/gh.log"; then
            pass "update PR script opens a PR when none is open"
        else
            fail "update PR script should create a PR when none is open: $(cat "${upr_tmp}/gh.log")"
        fi

        # Second run: main moved on, the old PR is still open. The branch
        # diverges from the remote's, so this also proves the force-push.
        upr_run 9.9.2 "7"
        if grep -q '^pr edit 7' "${upr_tmp}/gh.log" && ! grep -q '^pr create' "${upr_tmp}/gh.log"; then
            pass "update PR script edits the open PR instead of opening another"
        else
            fail "update PR script should edit PR 7 and not create: $(cat "${upr_tmp}/gh.log")"
        fi

        remote_branches=$(git -C "${upr_tmp}/remote.git" for-each-ref --format='%(refname:short)' refs/heads | grep -v '^main$' || true)
        if [[ "${remote_branches}" == "chore/update-deps" ]]; then
            pass "update PR script reuses the single chore/update-deps branch"
        else
            fail "expected only chore/update-deps on the remote, got: ${remote_branches}"
        fi

        remote_version=$(git -C "${upr_tmp}/remote.git" show chore/update-deps:socket-proxy/config.yaml | sed -n 's/^version: //p')
        if [[ "${remote_version}" == "9.9.2" ]]; then
            pass "update PR branch holds the latest run's changes"
        else
            fail "update PR branch has version ${remote_version}, expected 9.9.2"
        fi
    else
        fail "scripts/open-update-pr.sh missing or not executable"
    fi
    rm -rf "${upr_tmp}"
else
    skip "git not available - skipping update PR script checks"
fi

# ---------------------------------------------------------------------------
section "CIDR validation"
# ---------------------------------------------------------------------------

# Load is_valid_cidr directly from the run script
eval "$(sed -n '/^is_valid_cidr()/,/^}/p' "${RUN_SCRIPT}")"

valid_cidrs=(
    "192.168.1.5"
    "192.168.1.0/24"
    "10.0.0.0/8"
    "0.0.0.0/0"
    "255.255.255.255"
    "172.16.0.0/12"
    "::"
    "::1"
    "::1/128"
    "::ffff:192.168.1.0/112"
    "::ffff:192.168.1.0/120"
    "2001:db8::/32"
    "2001:db8:0:0:0:0:0:1/64"
    "1:2:3:4:5:6:7:8"
    "1:2:3:4:5:6:7::"
    "1::2:3:4:5:6:7"
    "1:2:3:4:5:6:192.168.1.1"
    "fe80::1"
    "FE80::ABCD"
)

invalid_cidrs=(
    "not-an-ip"
    "256.1.1.1"
    "192.168.1.0/33"
    "192.168.1"
    "192.168.1.0/"
    "999.999.999.999"
    "plaintext"
    "192.168.1.1/24/extra"
    "10.0.0.0/33"
    ""
    ":"
    ":::"
    "::::"
    "1.2.3.4.5"
    "1.2.3.4.5:"
    "....:...."
    "fe80:::1"
    "1::2::3"
    "gggg::1"
    "12345::1"
    "2001:db8::/129"
    "::1/"
    "1:2:3:4:5:6:7"
    "1:2:3:4:5:6:7:8:9"
    "1:2:3:4:5:6:7:8::"
    "::ffff:256.1.1.1"
    "fe80::1%eth0"
)

for cidr in "${valid_cidrs[@]}"; do
    if is_valid_cidr "$cidr"; then
        pass "valid CIDR accepted: ${cidr}"
    else
        fail "valid CIDR rejected: ${cidr}"
    fi
done

for cidr in "${invalid_cidrs[@]}"; do
    if ! is_valid_cidr "$cidr"; then
        pass "invalid CIDR rejected: ${cidr}"
    else
        fail "invalid CIDR accepted: ${cidr}"
    fi
done

# ---------------------------------------------------------------------------
section "Template rendering"
# ---------------------------------------------------------------------------

TEMPLATE="${ADDON_DIR}/rootfs/templates/haproxy.cfg"
TEMP_CFG=$(mktemp)

# Empty allowlist: no tcp-request rule or acl line
ALLOWED_SRC_ACL=""
ALLOWED_SRC_REJECT=""
sed \
    -e "s|@@BIND_PROTO@@|:2375|g" \
    -e "s|@@ALLOWED_SRC_ACL@@|${ALLOWED_SRC_ACL}|g" \
    -e "s|@@ALLOWED_SRC_REJECT@@|${ALLOWED_SRC_REJECT}|g" \
    "${TEMPLATE}" > "${TEMP_CFG}"

if ! grep -q "tcp-request connection reject" "${TEMP_CFG}"; then
    pass "empty ALLOWED_CIDRS: no tcp-request rule in rendered config"
else
    fail "empty ALLOWED_CIDRS: tcp-request rule should not be present"
fi

if ! grep -q "acl allowed_src" "${TEMP_CFG}"; then
    pass "empty ALLOWED_CIDRS: no acl allowed_src line in rendered config"
else
    fail "empty ALLOWED_CIDRS: acl allowed_src line should not be present"
fi

# Non-empty allowlist: both acl and tcp-request lines present
ALLOWED_SRC_ACL="acl allowed_src src -f /run/haproxy/allowed_ips.acl"
ALLOWED_SRC_REJECT="tcp-request connection reject if !allowed_src"
sed \
    -e "s|@@BIND_PROTO@@|:2375|g" \
    -e "s|@@ALLOWED_SRC_ACL@@|${ALLOWED_SRC_ACL}|g" \
    -e "s|@@ALLOWED_SRC_REJECT@@|${ALLOWED_SRC_REJECT}|g" \
    "${TEMPLATE}" > "${TEMP_CFG}"

if grep -q "tcp-request connection reject if !allowed_src" "${TEMP_CFG}"; then
    pass "non-empty ALLOWED_CIDRS: tcp-request reject rule in rendered config"
else
    fail "non-empty ALLOWED_CIDRS: tcp-request reject rule missing from rendered config"
fi

if grep -q "acl allowed_src src -f /run/haproxy/allowed_ips.acl" "${TEMP_CFG}"; then
    pass "non-empty ALLOWED_CIDRS: acl allowed_src line in rendered config"
else
    fail "non-empty ALLOWED_CIDRS: acl allowed_src line missing from rendered config"
fi

# All-invalid allowlist must fail closed rather than start unrestricted
if sed -n '/^# Process source-IP allowlist/,/^sed/p' "${RUN_SCRIPT}" \
    | grep -q 'elif (( CIDR_ENTRIES > 0 )); then'; then
    pass "all-invalid ALLOWED_CIDRS: run script fails closed"
else
    fail "all-invalid ALLOWED_CIDRS: run script missing fail-closed guard"
fi
if sed -n '/^# Process source-IP allowlist/,/^sed/p' "${RUN_SCRIPT}" \
    | grep -q 'bashio::exit.nok'; then
    pass "all-invalid ALLOWED_CIDRS: run script exits non-zero"
else
    fail "all-invalid ALLOWED_CIDRS: run script does not exit non-zero"
fi

# @@BIND_PROTO@@ substitution unaffected by multi-expression sed
if grep -q ":2375" "${TEMP_CFG}" && ! grep -q "@@BIND_PROTO@@" "${TEMP_CFG}"; then
    pass "@@BIND_PROTO@@ substitution unaffected by multi-expression sed"
else
    fail "@@BIND_PROTO@@ substitution broken by multi-expression sed"
fi

rm -f "${TEMP_CFG}"

# ---------------------------------------------------------------------------
section "Docker build"
# ---------------------------------------------------------------------------

if command -v docker &>/dev/null; then
    TMPBUILD=$(mktemp)
    if docker build \
        --build-arg BUILD_FROM=ghcr.io/home-assistant/amd64-base:3.24 \
        -t socket-proxy-test \
        "${ADDON_DIR}" >"${TMPBUILD}" 2>&1; then
        pass "docker build succeeds"
    else
        fail "docker build failed"
        tail -20 "${TMPBUILD}"
    fi
    rm -f "${TMPBUILD}"
else
    skip "docker not available"
fi

# ---------------------------------------------------------------------------
section "ACL behaviour"
# ---------------------------------------------------------------------------

# Runs tests/acl_harness.sh inside the image built above, so the shipped
# HAProxy and template are exercised against a stub backend.
HARNESS="${REPO_ROOT}/tests/acl_harness.sh"

# Every bool option must be reset between harness cases
harness_toggles=$(grep '^TOGGLES=' "${HARNESS}")
missing_toggles=""
for opt in $(sed -n '/^schema:/,$p' "${ADDON_DIR}/config.yaml" | sed -n 's/^  \([A-Z0-9_]*\): bool.*/\1/p'); do
    [[ "${opt}" == DISABLE_IPV6 ]] && continue
    grep -qw "${opt}" <<< "${harness_toggles}" || missing_toggles+=" ${opt}"
done
if [[ -z "${missing_toggles}" ]]; then
    pass "ACL harness TOGGLES covers every bool option"
else
    fail "ACL harness TOGGLES missing:${missing_toggles}"
fi

if command -v docker &>/dev/null && docker image inspect socket-proxy-test &>/dev/null; then
    harness_rc=0
    harness_out=$(docker run --rm --entrypoint bash \
        -v "${REPO_ROOT}/tests:/tests:ro" \
        socket-proxy-test /tests/acl_harness.sh 2>&1) || harness_rc=$?
    while IFS= read -r line; do
        case "${line}" in
            "PASS: "*) pass "${line#PASS: }" ;;
            "FAIL: "*) fail "${line#FAIL: }" ;;
        esac
    done <<< "${harness_out}"
    if [[ ${harness_rc} -ne 0 ]] || ! grep -qx 'DONE' <<< "${harness_out}"; then
        fail "ACL harness did not complete (exit ${harness_rc})"
        tail -20 <<< "${harness_out}"
    fi
else
    skip "docker or socket-proxy-test image not available - skipping ACL behaviour"
fi

# ---------------------------------------------------------------------------
section "Allowlist read"
# ---------------------------------------------------------------------------

# Runs read_allowed_cidrs from the run script against the real bashio in the
# image, with the Supervisor options call stubbed. A stubbed bashio::config
# would hide the bug this guards: bashio prints arrays without a trailing
# newline, which made a one-entry allowlist read as empty (fail open).
if command -v docker &>/dev/null && docker image inspect socket-proxy-test &>/dev/null; then
    read_fn=$(sed -n '/^read_allowed_cidrs()/,/^}/p' "${RUN_SCRIPT}")
    allowlist_cases=(
        '[]|'
        '["not-a-cidr"]|not-a-cidr'
        '["10.0.10.10/32"]|10.0.10.10/32'
        '["10.0.10.10/32","127.0.0.1/32","::1"]|10.0.10.10/32,127.0.0.1/32,::1'
    )
    for case in "${allowlist_cases[@]}"; do
        cidrs="${case%%|*}" expected="${case#*|}"
        got=$(docker run --rm -i --entrypoint bash -e CIDRS="${cidrs}" socket-proxy-test -s 2>&1 <<EOF
source /usr/lib/bashio/bashio.sh >/dev/null 2>&1
# Newer bashio calls app.config, older addon.config; stub both
bashio::app.config() { printf '{"ALLOWED_CIDRS":%s}' "\${CIDRS}"; }
bashio::addon.config() { bashio::app.config; }
${read_fn}
read_allowed_cidrs | paste -sd, -
EOF
)
        if [[ "${got}" == "${expected}" ]]; then
            pass "allowlist ${cidrs} reads as '${expected}'"
        else
            fail "allowlist ${cidrs} reads as '${got}', expected '${expected}'"
        fi
    done
else
    skip "docker or socket-proxy-test image not available - skipping allowlist read"
fi

# ---------------------------------------------------------------------------
section "Fatal start halts the container"
# ---------------------------------------------------------------------------

# With no Supervisor, the run script cannot start. The finish script must
# halt the container with a non-zero exit, not let s6 restart run forever.
# It used s6-test and the s6-overlay v2 scandir, both gone in v3, and looped.
if command -v docker &>/dev/null && docker image inspect socket-proxy-test &>/dev/null; then
    finish_name="socket-proxy-finish-test-$$"
    finish_rc=0
    timeout 60 docker run --rm --name "${finish_name}" socket-proxy-test >/dev/null 2>&1 || finish_rc=$?
    docker rm -f "${finish_name}" >/dev/null 2>&1 || true
    if [[ ${finish_rc} -eq 124 ]]; then
        fail "container still running after 60s - finish script did not halt it"
    elif [[ ${finish_rc} -eq 0 ]]; then
        fail "container exited 0 after a fatal start - exit code not propagated"
    else
        pass "fatal start halts the container (exit ${finish_rc})"
    fi
else
    skip "docker or socket-proxy-test image not available - skipping finish halt"
fi

# ---------------------------------------------------------------------------
section "Summary"
# ---------------------------------------------------------------------------

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"

if [[ ${FAIL} -gt 0 ]]; then
    exit 1
fi
