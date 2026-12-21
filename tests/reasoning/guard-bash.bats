#!/usr/bin/env bats
# guard-bash.sh: PreToolUse hook that denies heavy Node/Chromium commands on the reasoning side.

load helpers

setup() {
  GUARD="$REASONING_DIR/hooks/guard-bash.sh"
}

# Feed a Bash tool call with command $1 to the guard.
guard() {
  jq -n --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c},session_id:"t",cwd:"/tmp"}' | "$GUARD"
}

# Assert the guard denies command $1 and names segment $2 (default: $1).
assert_denied() {
  run guard "$1"
  [ "$status" -eq 0 ] || { echo "status $status for: $1"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = deny ] \
    || { echo "not denied: $1 -> '$output'"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$output")" = PreToolUse ]
  local reason
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")"
  [[ "$reason" == "local-offload: '${2:-$1}' is heavy Node/Chromium work;"* ]] \
    || { echo "wrong reason for: $1 -> $reason"; return 1; }
}

assert_allowed() {
  run guard "$1"
  [ "$status" -eq 0 ] || { echo "status $status for: $1"; return 1; }
  [ -z "$output" ] || { echo "not allowed: $1 -> $output"; return 1; }
}

@test "denied: the brief's heavy commands" {
  assert_denied 'npx vite build'
  assert_denied 'npm run build'
  assert_denied 'pnpm dev'
  assert_denied 'yarn build:prod'
  assert_denied 'cd app && npm run dev' 'npm run dev'
  assert_denied 'FOO=1 vitest run'
  assert_denied 'node_modules/.bin/tsc -p .'
  assert_denied 'npx playwright install chromium'
  assert_denied 'npm install'
  assert_denied 'npm ci'
  assert_denied 'ls; tsc --noEmit' 'tsc --noEmit'
  assert_denied 'echo $(tsc)' 'tsc'
  assert_denied 'timeout 60 npm test'
}

@test "deny reason is the exact text with the segment and the escape hatch" {
  run guard 'cd app && npm run dev'
  local reason
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")"
  [ "$reason" = "local-offload: 'npm run dev' is heavy Node/Chromium work; it must not run on this 2 GB reasoning host. Run it on the working side: ~/.claude/skills/local-offload/reasoning/work-task.sh --cmd 'npm run dev' (or a named task: typecheck, build, dev-start). If you believe this is a false positive and the command is genuinely light, ask the user; only with their agreement prefix the command with LOCAL_OFFLOAD_ALLOW_HEAVY=1." ]
}

@test "allowed: the brief's light and offloaded commands" {
  assert_allowed "\$WORK --cmd 'npm run build'"
  assert_allowed '~/.claude/skills/local-offload/reasoning/work-task.sh build'
  assert_allowed '"$WORK" typecheck'
  assert_allowed "\$WORK --cmd - <<'PS'
npm run build
PS"
  assert_allowed 'git commit -m "fix vite config"'
  assert_allowed 'grep -rn tsc src'
  assert_allowed 'cat vite.config.ts'
  assert_allowed 'ls node_modules/.bin/vite'
  assert_allowed 'npm install -g chrome-devtools-mcp'
  assert_allowed 'npm view vite version'
  assert_allowed 'LOCAL_OFFLOAD_ALLOW_HEAVY=1 npx tsc --version'
}

@test "allowed: empty input, non-JSON input, JSON without a command" {
  run "$GUARD" </dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run "$GUARD" <<<'this is not json {'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run "$GUARD" <<<'{"tool_name":"Bash","tool_input":{}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run "$GUARD" <<<'{"tool_name":"Bash","tool_input":{"command":42}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "allowed: jq missing (a broken guard never blocks)" {
  mkdir -p "$BATS_TEST_TMPDIR/nojq"
  ln -s "$(command -v bash)" "$BATS_TEST_TMPDIR/nojq/bash"
  local json
  json="$(jq -n '{tool_name:"Bash",tool_input:{command:"npm run build"}}')"
  PATH="$BATS_TEST_TMPDIR/nojq" run "$GUARD" <<<"$json"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "allowed: \$WORK variants and quoted heavy words" {
  assert_allowed "\$WORK --cmd \"npm run build\""
  assert_allowed "\${WORK} --cmd 'npx vite build'"
  assert_allowed '"${WORK}" build'
  assert_allowed 'cd app && $WORK --cmd "pnpm dev" && echo done'
  assert_allowed 'bash ~/.claude/skills/local-offload/reasoning/work-task.sh typecheck'
  assert_allowed 'echo "npm run build"'
  assert_allowed "echo 'vite; tsc'"
  assert_allowed 'git log --grep=vite'
  assert_allowed 'git log --grep="npm run build"'
  assert_allowed 'grep -E "vite|tsc" package.json | head'
  assert_allowed '$WORK --cmd "npm ci
npm run build"'
  assert_allowed 'echo ${#arr[@]} $# "$@"'
  assert_allowed 'git commit -m "$(cat <<'"'"'EOF'"'"'
Run vite on the working side
npm run build
tsc --noEmit
EOF
)"'
}

@test "allowed: lookups and read-only tools that mention heavy names" {
  assert_allowed 'which vite tsc'
  assert_allowed 'command -v vite'
  assert_allowed 'type tsc'
  assert_allowed 'find . -name vite.config.ts'
  assert_allowed 'rg -n "npm run dev" README.md'
  assert_allowed 'sed -n 1,20p node_modules/.bin/tsc'
  assert_allowed 'npm run'
  assert_allowed 'npm run lint'
  assert_allowed 'npm ls vite'
  assert_allowed 'npm i --global typescript'
  assert_allowed 'yarn global add serve'
  assert_allowed 'npx -p typescript --version'
  assert_allowed 'echo ok 2>&1 | tee log'
  assert_allowed 'ls # then: npm run build; vite'
}

@test "allowed: heredoc bodies of any command are skipped" {
  assert_allowed "cat > notes.txt <<EOF
npm run build
vite
EOF"
  assert_allowed "cat <<-\"END\"
	tsc --noEmit
	END
echo after"
  assert_allowed "\$WORK --cmd - -NoFlush <<'PS'
npm ci; npm run build && npx playwright install chromium
PS
echo synced"
}

@test "denied: heavy commands after a heredoc or on later lines" {
  assert_denied "cat <<EOF
text
EOF
npm run build" 'npm run build'
  assert_denied 'echo start
vite build' 'vite build'
  assert_denied 'npm \
  run build' 'npm \
  run build'
}

@test "denied: wrappers, prefixes and package-manager variants" {
  assert_denied 'sudo npm ci'
  assert_denied 'env NODE_ENV=production npm run build'
  assert_denied 'nohup vite --host &' 'nohup vite --host'
  assert_denied 'time tsc -b'
  assert_denied 'nice -n 10 webpack'
  assert_denied 'exec next dev'
  assert_denied 'command vitest'
  assert_denied 'timeout -s KILL 30 jest'
  assert_denied 'FOO=1 BAR=2 sudo -u web env X=1 npm start'
  assert_denied './node_modules/.bin/vite'
  assert_denied 'npx --yes vite@5 build'
  assert_denied 'bunx tsc'
  assert_denied 'pnpx playwright test'
  assert_denied 'pnpm dlx vite'
  assert_denied 'pnpm exec tsc --noEmit'
  assert_denied 'yarn exec vitest'
  assert_denied 'npm exec -- vite build'
  assert_denied 'npm run-script build'
  assert_denied 'npm run --silent test:unit'
  assert_denied 'pnpm --filter app build'
  assert_denied 'pnpm -C app dev:web'
  assert_denied 'pnpm -w add -D vite'
  assert_denied 'pnpm -w build'
  assert_denied 'pnpm run --filter app build'
  assert_denied 'npm -w app run build'
  assert_denied 'pnpm typecheck'
  assert_denied 'yarn e2e'
  assert_denied 'bun run dev'
  assert_denied 'bun test'
  assert_denied 'npm t'
  assert_denied 'npm start'
  assert_denied 'npm i -D vite'
  assert_denied 'pnpm add three'
  assert_denied 'bun install'
  assert_denied 'yarn'
  assert_denied 'google-chrome-stable --headless'
  assert_denied 'chromium-browser --version'
  assert_denied 'vue-tsc --noEmit'
}

@test "denied: heavy command in subshells, groups, conditionals and pipes" {
  assert_denied '(cd app && vite build)' 'vite build'
  assert_denied '{ tsc; }' '{ tsc'
  assert_denied 'if true; then npm run build; fi' 'then npm run build'
  assert_denied 'for f in a b; do tsc $f; done' 'do tsc $f'
  assert_denied 'npm run build | tail -5' 'npm run build'
  assert_denied 'false || npm test' 'npm test'
  assert_denied 'echo `tsc`' 'tsc'
  assert_denied 'echo "built: $(npm run build)"' 'npm run build'
  assert_denied 'x=$(vite build 2>&1)' 'vite build 2>&1'
  assert_denied '! vitest' '! vitest'
  assert_denied 'diff <(tsc a) b' 'tsc a'
  assert_denied 'case $x in a) vite;; esac' 'vite'
  assert_denied "echo \$'it\\'s'; tsc" 'tsc'
}

@test "escape hatch applies only at the start of the command" {
  assert_allowed 'LOCAL_OFFLOAD_ALLOW_HEAVY=1 npm run build'
  assert_allowed '  LOCAL_OFFLOAD_ALLOW_HEAVY=1 vite --version'
  assert_denied 'cd app && LOCAL_OFFLOAD_ALLOW_HEAVY=1 vite build' 'LOCAL_OFFLOAD_ALLOW_HEAVY=1 vite build'
}

@test "known gaps: commands hidden in strings are not inspected" {
  # Documented false negatives: the guard masks quoted text, so it cannot see these.
  assert_allowed "bash -c 'vite build'"
  assert_allowed 'sh -c "npm run build"'
  assert_allowed "eval 'tsc'"
  # An unquoted heredoc body still expands $(...), but bodies are not inspected.
  assert_allowed 'cat <<EOF
$(vite)
EOF'
}

@test "single quotes in the segment are escaped in the suggested --cmd" {
  run guard "npx vite build --base './x/'"
  local reason
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")"
  [[ "$reason" == *"--cmd 'npx vite build --base '\\''./x/'\\'''"* ]]
}

# Best-of-3 wall time in ms of guarding command $1 (sets BEST_MS and OUT).
best_of_3() {
  local r start end ms
  BEST_MS=999999
  for r in 1 2 3; do
    start=$(date +%s%N)
    OUT="$(guard "$1")"
    end=$(date +%s%N)
    ms=$(((end - start) / 1000000))
    ((ms < BEST_MS)) && BEST_MS=$ms
  done
  return 0
}

@test "runs in under GUARD_TIME_LIMIT_MS (default 50) per call, best of 3" {
  local c limit=${GUARD_TIME_LIMIT_MS:-50}
  for c in 'npm run build' "\$WORK --cmd - <<'PS'
npm run build
PS" 'git commit -m "fix vite config"' 'cd app && FOO=1 npx --yes vite@5 build | tail -5'; do
    best_of_3 "$c"
    ((BEST_MS < limit)) || { echo "took $BEST_MS ms (limit $limit): $c"; return 1; }
  done
}

@test "a 60 KB command finishes within 20 x GUARD_TIME_LIMIT_MS (default 1 s), best of 3" {
  local big long limit=$((${GUARD_TIME_LIMIT_MS:-50} * 20))
  big="$(head -c 45000 /dev/zero | tr '\0' 'a' | fold -w 100)"
  long="$(head -c 20000 /dev/zero | tr '\0' 'b')"
  best_of_3 "cat > f <<'EOF'
$big
EOF
echo '$long' && npm run build"
  ((BEST_MS < limit)) || { echo "took $BEST_MS ms (limit $limit)"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$OUT")" = deny ] || { echo "not denied"; return 1; }
}

# ---------------------------------------------------------------- worktrees next to the repository

# guard_in <dir> <command>: the guard with cwd <dir>.
guard_in() {
  jq -n --arg c "$2" --arg d "$1" '{tool_name:"Bash",tool_input:{command:$c},session_id:"t",cwd:$d}' | "$GUARD"
}

wt_repo() {
  REPO="$BATS_TEST_TMPDIR/dev/app"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  git -C "$REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
}

wt_decision() { if [[ -z $output ]]; then echo allow; else jq -r '.hookSpecificOutput.permissionDecision // "allow"' <<<"$output"; fi; }

@test "git worktree add inside the repository is denied, with the path next to it" {
  wt_repo
  for c in 'git worktree add .claude/worktrees/x' 'git worktree add -b x "sub dir/x"' "git -C '$REPO' worktree add '$REPO/in'" \
    'LOCAL_OFFLOAD_ALLOW_HEAVY=1 git worktree add inner' 'git worktree move ../app-x inner' "cd '$REPO' && git worktree add wt"; do
    run guard_in "$REPO" "$c"
    [ "$(wt_decision)" = deny ] || { echo "not denied: $c"; return 1; }
  done
  # cd into the repository first, through a glob, from another folder.
  run guard_in "$BATS_TEST_TMPDIR" "cd $BATS_TEST_TMPDIR/dev/a* && git worktree add .claude/worktrees/g"
  [ "$(wt_decision)" = deny ]
  run guard_in "$REPO" 'git worktree add .claude/worktrees/x'
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *"worktrees live next to the repository"*"Use $BATS_TEST_TMPDIR/dev/app-x instead."* ]]
}

@test "git worktree add next to the repository, and other commands, are allowed" {
  wt_repo
  for c in 'git worktree add ../app-x -b x' "git worktree add '$BATS_TEST_TMPDIR/dev/app-y'" 'git worktree list' 'echo git worktree add inner' \
    'git worktree remove .claude/worktrees/x' "cd '$BATS_TEST_TMPDIR' && git -C dev/app worktree add ../app-z" 'git commit -m "git worktree add inner"'; do
    run guard_in "$REPO" "$c"
    [ "$(wt_decision)" = allow ] || { echo "denied: $c -> $output"; return 1; }
  done
}
