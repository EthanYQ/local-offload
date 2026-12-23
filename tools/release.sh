#!/usr/bin/env bash
# Publish a release of local-offload and move both installs to it. For maintainers.
#
#   tools/release.sh vX.Y.Z [--dry-run] [--retest]
#
# Stops at the first failed step; nothing is tagged before every check and test passed.
#   1. checks: this checkout is on main, clean and equal to origin/main; vX.Y.Z is a new
#      semver tag above the newest one; CHANGELOG.md starts with "## vX.Y.Z — <date>"; a
#      PROTOCOL change since the last release raises at least the minor version.
#   2. tests: bats tests/reasoning, shellcheck, tests/run-working-portable.sh (pwsh here) and
#      tools/test-working.sh (the full Pester suite on the working side). That last run is
#      skipped when test-working.sh passed on the same working-side code (working/,
#      tests/working/, PROTOCOL, the script itself) in the last 7 days; --retest runs it anyway.
#   3. git tag -a vX.Y.Z, git push origin vX.Y.Z (--dry-run stops before this).
#   4. the installed skill's reasoning/self-update.sh: both installs, Claude Code's setup,
#      the bridge, the probe; both sides must end at vX.Y.Z. While another session uses the
#      bridge (reasoning/bridge-users.sh) this step is left out: UPDATE=deferred, exit 3. The
#      release is published; run the installed self-update.sh once the bridge is free.
# Published tags are never moved: fix forward with a new version.
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)"
source "$ROOT/reasoning/common.sh"
source "$ROOT/tools/pester-cache.sh"
proxy_apply
INSTALLED="${LOCAL_OFFLOAD_INSTALLED:-$HOME/.claude/skills/local-offload}"

version=""
dry=0
retest=0
while (($#)); do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --retest) retest=1; shift ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    v*) [[ -z "$version" ]] || die "one version only"; version="$1"; shift ;;
    *) die "Unknown argument: $1 (give the version as vX.Y.Z)" ;;
  esac
done
[[ "$version" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "give the version as vX.Y.Z"
new=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
g() { git -C "$ROOT" "$@"; }

# ---------------------------------------------------------------- 1. checks
info "checks"
[[ "$(g symbolic-ref --short -q HEAD)" == main ]] || die "not on main (other sessions may switch branches in this checkout)"
[[ -z "$(g status --porcelain)" ]] || die "uncommitted changes"
g fetch --quiet --tags origin || die "git fetch failed"
[[ "$(g rev-parse HEAD)" == "$(g rev-parse origin/main)" ]] || die "main differs from origin/main: push or pull first"
! g rev-parse -q --verify "refs/tags/$version" >/dev/null || die "$version exists already"
last="$(g tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
if [[ -n "$last" ]]; then
  [[ "$(printf '%s\n%s\n' "$last" "$version" | sort -V | tail -n 1)" == "$version" ]] || die "$version is not above $last"
  IFS=. read -r lmaj lmin _ <<<"${last#v}"
  old_protocol="$(g show "$last:PROTOCOL" 2>/dev/null | tr -d '[:space:]')"
  if [[ "$old_protocol" != "$(tr -d '[:space:]' <"$ROOT/PROTOCOL")" ]] && ((new[0] == lmaj && new[1] == lmin)); then
    die "PROTOCOL changed since $last ($old_protocol -> $(cat "$ROOT/PROTOCOL")): raise the minor version at least"
  fi
fi
head_entry="$(grep -m 1 '^## ' "$ROOT/CHANGELOG.md" || true)"
[[ "$head_entry" =~ ^##\ $version\ —\ [0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] ||
  die "CHANGELOG.md must start with '## $version — <yyyy-mm-dd>' (found: ${head_entry:-nothing})"
ok "checks passed (previous release: ${last:-none})"

# ---------------------------------------------------------------- 2. tests
info "tests"
command -v bats >/dev/null || die "bats not found"
bats "$ROOT/tests/reasoning" >/dev/null || die "bats tests/reasoning failed (run it to see why)"
ok "bats"
if command -v shellcheck >/dev/null; then
  (cd "$ROOT" && shellcheck -x reasoning/*.sh reasoning/hooks/*.sh reasoning/shell/*.bash tools/*.sh) || die "shellcheck failed"
  ok "shellcheck"
else
  warn "shellcheck not found: skipped"
fi
"$ROOT/tests/run-working-portable.sh" >/dev/null || die "tests/run-working-portable.sh failed (run it to see why)"
ok "PowerShell checks here"
if ((!retest)) && reused="$(pester_reusable "$ROOT")"; then
  ok "Pester on the working side: reusing the pass from $reused"
else
  "$ROOT/tools/test-working.sh" || die "Pester on the working side failed"
fi

if ((dry)); then
  ok "dry run: $version would be tagged now"
  exit 0
fi

# ---------------------------------------------------------------- 3. tag
g tag -a "$version" -m "$version"
g push --quiet origin "$version" || die "git push origin $version failed; the local tag stays: retry the push"
ok "tagged and pushed $version"

# ---------------------------------------------------------------- 4. update both installs
if ! users="$("$ROOT/reasoning/bridge-users.sh")"; then
  printf '%s\n' "$users"
  warn "another session is using the bridge: neither install was updated. When it is done: $INSTALLED/reasoning/self-update.sh"
  echo "UPDATE=deferred"
  exit 3
fi
out="$("$INSTALLED/reasoning/self-update.sh")" || true
printf '%s\n' "$out"
[[ "$(value_of REASONING_TO "$out")" == "$version" && "$(value_of WORKING_TO "$out")" == "$version" ]] ||
  die "the installs did not both reach $version: read the results above"
ok "both installs at $version"
