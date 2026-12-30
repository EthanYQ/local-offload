#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  PROBE="$REASONING_DIR/probe.sh"
  # probe.sh needs a listening tunnel and the managed ssh alias block.
  cat >"$BATS_TEST_TMPDIR/bin/ss" <<'SS'
#!/usr/bin/env bash
echo LISTEN
SS
  chmod +x "$BATS_TEST_TMPDIR/bin/ss"
  export SSH_CONFIG="$BATS_TEST_TMPDIR/ssh_config"
  printf '# >>> local-offload fake >>>\nHost fake\n# <<< local-offload fake <<<\n' >"$SSH_CONFIG"
  # Fake ssh: `-Task __version__` (FAKE_VERSION_OUT / _EXIT) and `-Task project-lookup`
  # (FAKE_LOOKUP_OUT) are answered specially; every other call gets the harmless output
  # the other checks need.
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
cmd="${!#}"
if [[ "$cmd" == *"-Task __version__"* ]]; then
  printf '%s\n' "$FAKE_VERSION_OUT"
  exit "${FAKE_VERSION_EXIT:-0}"
fi
if [[ "$cmd" == *"-Task project-lookup"* ]]; then
  printf '%s\n' "$FAKE_LOOKUP_OUT"
  exit 0
fi
echo run-task-ok
SSH
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
  export LOCAL_PROTOCOL
  LOCAL_PROTOCOL="$(tr -d '[:space:]' <"$REPO_ROOT/PROTOCOL")"
}

protocol_line() { grep -A1 'protocol' <<<"$output"; }

@test "equal protocols give [ OK ] protocol" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"$'\nREV=abc1234'
  run "$PROBE"
  [[ "$output" == *"[ OK ] protocol"* ]]
  [[ "$output" == *"abc1234"* ]]
}

@test "a lower working-side protocol fails and says self-update" {
  export FAKE_VERSION_OUT=$'PROTOCOL=0\nREV=abc1234'
  run "$PROBE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"[FAIL] protocol"* ]]
  [[ "$(protocol_line)" == *"self-update"* ]]
}

@test "a higher working-side protocol fails and says to self-update here" {
  export FAKE_VERSION_OUT=$'PROTOCOL=99\nREV=abc1234'
  run "$PROBE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"[FAIL] protocol"* ]]
  [[ "$(protocol_line)" == *"reasoning/self-update.sh"* ]]
}

@test "the protocol line shows the working side's release tag" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"$'\nREV=v1.2.0'
  run "$PROBE"
  [[ "$output" == *"[ OK ] protocol"* ]]
  [[ "$output" == *"working side at v1.2.0"* ]]
  [[ "$output" != *"v1.2.0 (no release tag)"* ]]
}

@test "the protocol line marks a working side without a release tag" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"$'\nREV=abc1234'
  run "$PROBE"
  [[ "$output" == *"working side at abc1234 (no release tag)"* ]]
}

@test "a working side that does not know __version__ warns, with self-update" {
  export FAKE_VERSION_OUT='未知任务：__version__'
  export FAKE_VERSION_EXIT=1
  run "$PROBE"
  [[ "$output" == *"[WARN] protocol"* ]]
  [[ "$(protocol_line)" == *"self-update"* ]]
  [[ "$output" != *"[FAIL] protocol"* ]]
}

hooks_line() { grep -A1 '] hooks' <<<"$output"; }

# write_hooks_settings <script>...: ~/.claude/settings.json with marked entries for those hooks.
write_hooks_settings() {
  mkdir -p "$HOME/.claude"
  local s args=()
  for s in "$@"; do args+=("\"\$HOME/.claude/skills/local-offload/reasoning/hooks/$s\" #local-offload"); done
  jq -n '$ARGS.positional as $c | {hooks: {
      PreToolUse: [$c[] | select(test("guard-")) | {matcher: (if test("guard-bash") then "Bash" else "^mcp__chrome-devtools__.*$" end), hooks: [{type: "command", command: .}]}],
      SessionStart: [$c[] | select(test("session-start")) | {hooks: [{type: "command", command: .}]}],
      WorktreeCreate: [$c[] | select(test("worktree-create")) | {hooks: [{type: "command", command: .}]}],
      WorktreeRemove: [$c[] | select(test("worktree-remove")) | {hooks: [{type: "command", command: .}]}]
    }}' --args "${args[@]}" >"$HOME/.claude/settings.json"
}

@test "hooks not installed: [WARN] hooks with setup-claude.sh as the fix" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  run "$PROBE"
  [[ "$output" == *"[WARN] hooks"* ]]
  [[ "$(hooks_line)" == *"fix: reasoning/setup-claude.sh"* ]]
}

@test "one hook missing: [WARN] hooks names it" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  write_hooks_settings guard-bash.sh session-start.sh
  run "$PROBE"
  [[ "$(hooks_line)" == *"[WARN] hooks"*"guard-chrome"* ]]
  [[ "$(hooks_line)" != *"guard-bash"* ]]
}

@test "all six hooks installed: [ OK ] hooks" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  write_hooks_settings guard-bash.sh guard-chrome.sh guard-private.sh session-start.sh worktree-create.sh worktree-remove.sh
  run "$PROBE"
  [[ "$output" == *"[ OK ] hooks"* ]]
}

@test "worktree-plugin: a warning when missing, ok when enabled, info when disabled" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  run "$PROBE"
  [[ "$output" == *"[WARN] worktree-plugin"* ]]
  mkdir -p "$HOME/.claude"
  echo '{"enabledPlugins":{"local-offload-worktrees@local-offload":true}}' >"$HOME/.claude/settings.json"
  run "$PROBE"
  [[ "$output" == *"[ OK ] worktree-plugin"* ]]
  echo '{"enabledPlugins":{"local-offload-worktrees@local-offload":false}}' >"$HOME/.claude/settings.json"
  run "$PROBE"
  [[ "$output" == *"[INFO] worktree-plugin"* ]]
}

working_git_line() { grep -A1 'working-git' <<<"$output"; }

@test "a paired project whose working-side folder has .git: [WARN] working-git with project-detach-git" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  export LOCAL_OFFLOAD_PROJECT_DIR="$BATS_TEST_TMPDIR/my-app"
  mkdir -p "$LOCAL_OFFLOAD_PROJECT_DIR"
  export FAKE_LOOKUP_OUT=$'PAIRED=my-app\r\nPAIRED_HAS_GIT=1\r'
  run "$PROBE"
  [[ "$output" == *"[ OK ] paired"*"project my-app"* ]]
  [[ "$(working_git_line)" == *"[WARN] working-git"*"still has its own .git"* ]]
  [[ "$(working_git_line)" == *'fix: $WORK --project my-app project-detach-git'* ]]
  [[ "$output" != *"git-eol"* ]]
  [[ "$output" != *"git-align"* ]]
}

@test "a paired project without a working-side .git: no working-git line" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  export LOCAL_OFFLOAD_PROJECT_DIR="$BATS_TEST_TMPDIR/my-app"
  mkdir -p "$LOCAL_OFFLOAD_PROJECT_DIR"
  export FAKE_LOOKUP_OUT=$'PAIRED=my-app\r\nPAIRED_HAS_GIT=0\r'
  run "$PROBE"
  [[ "$output" == *"[ OK ] paired"* ]]
  [[ "$output" != *"working-git"* ]]
}

@test "a paired project outside the mirror root: [WARN] working-mirror with pair.sh --relocate" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  export LOCAL_OFFLOAD_PROJECT_DIR="$BATS_TEST_TMPDIR/my-app"
  mkdir -p "$LOCAL_OFFLOAD_PROJECT_DIR"
  export FAKE_LOOKUP_OUT=$'PAIRED=my-app\r\nPAIRED_WORKING=D:\\dev\\my-app\r\nPAIRED_OUTSIDE=1\r\nMIRROR_ROOT=D:\\mirror\r'
  run "$PROBE"
  [[ "$(grep -A1 'working-mirror' <<<"$output")" == *"[WARN] working-mirror"*'D:\dev\my-app is outside the mirror root D:\mirror'*"pair.sh --relocate"* ]]
  export FAKE_LOOKUP_OUT=$'PAIRED=my-app\r\nPAIRED_OUTSIDE=0\r'
  run "$PROBE"
  [[ "$output" != *"working-mirror"* ]]
}

@test "an unpaired project: [WARN] paired with pair.sh --status" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"
  export LOCAL_OFFLOAD_PROJECT_DIR="$BATS_TEST_TMPDIR/my-app"
  mkdir -p "$LOCAL_OFFLOAD_PROJECT_DIR"
  export FAKE_LOOKUP_OUT=$'PAIRED=\r\nPAIRED_HAS_GIT=0\r'
  run "$PROBE"
  [[ "$(grep -A1 '] paired' <<<"$output")" == *"[WARN] paired"*"pair.sh --status"* ]]
}
