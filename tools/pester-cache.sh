# shellcheck shell=bash
# Record of full Pester passes on the working side, so tools/release.sh can skip a run on
# working-side code that already passed. Sourced by tools/test-working.sh and tools/release.sh.
#
# Key: a hash of the committed trees and blobs the run depends on (PESTER_PATHS at HEAD).
# A pass is recorded only when those paths have no uncommitted or untracked changes, because
# test-working.sh copies the working tree: a dirty tree must not stand for a commit.
# Records live per machine in ~/.cache/local-offload/pester-passed/<key>, never in the repo.

PESTER_PATHS=(working tests/working PROTOCOL tools/test-working.sh)
PESTER_CACHE_DIR="${LOCAL_OFFLOAD_PESTER_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/local-offload/pester-passed}"
PESTER_CACHE_MAX_AGE=$((7 * 24 * 3600)) # PowerShell, Pester or Windows may change meanwhile

# pester_key <root>: prints the key for HEAD; fails when a path is missing at HEAD.
pester_key() {
  local root="$1" ids p
  ids="$(for p in "${PESTER_PATHS[@]}"; do git -C "$root" rev-parse --verify -q "HEAD:$p" || return 1; done)" || return 1
  printf '%s\n' "$ids" | sha256sum | cut -c1-64
}

# pester_tree_clean <root>: true when the working tree matches HEAD for every path.
pester_tree_clean() {
  [[ -z "$(git -C "$1" status --porcelain --untracked-files=all -- "${PESTER_PATHS[@]}")" ]]
}

# pester_record <root> <passed>: records a pass for HEAD; prints why when it does not.
pester_record() {
  local root="$1" passed="$2" key
  pester_tree_clean "$root" || { info "Pester pass not recorded: uncommitted changes under ${PESTER_PATHS[*]}"; return 0; }
  key="$(pester_key "$root")" || return 0
  mkdir -p "$PESTER_CACHE_DIR"
  printf 'epoch=%s\ndate=%s\ncommit=%s\npassed=%s\n' "$(date +%s)" "$(date '+%Y-%m-%d %H:%M')" \
    "$(git -C "$root" rev-parse --short HEAD)" "$passed" >"$PESTER_CACHE_DIR/$key"
}

# pester_reusable <root>: prints "<date> (<commit>, N passed)" and succeeds when a pass for
# HEAD is recorded, at most PESTER_CACHE_MAX_AGE old, and the tree is clean.
pester_reusable() {
  local root="$1" key file epoch
  pester_tree_clean "$root" || return 1
  key="$(pester_key "$root")" || return 1
  file="$PESTER_CACHE_DIR/$key"
  [[ -f "$file" ]] || return 1
  epoch="$(sed -n 's/^epoch=//p' "$file")"
  [[ "$epoch" =~ ^[0-9]+$ ]] && (($(date +%s) - epoch <= PESTER_CACHE_MAX_AGE)) || return 1
  printf '%s (%s, %s passed)\n' "$(sed -n 's/^date=//p' "$file")" "$(sed -n 's/^commit=//p' "$file")" \
    "$(sed -n 's/^passed=//p' "$file")"
}
