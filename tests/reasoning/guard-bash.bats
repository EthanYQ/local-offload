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

# ---------------------------------------------------------------- PowerShell sent to the working side
# Synthetic hook input only: nothing here is ever run on the working side.

# Assert that command $1 is refused and the reason contains each further argument.
assert_ps_denied() {
  local reason want
  run guard "$1"
  [ "$status" -eq 0 ] || { echo "status $status for: $1"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output" 2>/dev/null)" = deny ] || { echo "not denied: $1 -> '$output'"; return 1; }
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")"
  shift
  for want in "PowerShell for the working side" "$@"; do
    [[ "$reason" == *"$want"* ]] || { echo "reason lacks '$want': $reason"; return 1; }
  done
}

# The same for a script $1 sent inline and as a heredoc; assert_ps_ok: both allowed.
ps_inline() { printf '$WORK --cmd %s -NoFlush' "'${1//\'/\'\\\'\'}'"; }
ps_heredoc() { printf "%s --cmd - -NoFlush <<'PS'\n%s\nPS" '~/.claude/skills/local-offload/reasoning/work-task.sh' "$1"; }
assert_script_denied() {
  assert_ps_denied "$(ps_inline "$1")" "${@:2}" && assert_ps_denied "$(ps_heredoc "$1")" "${@:2}"
}
assert_script_ok() {
  assert_allowed "$(ps_inline "$1")" && assert_allowed "$(ps_heredoc "$1")"
}

@test "PowerShell: a helper named like an alias is refused (heredoc, function rd)" {
  local script='$ErrorActionPreference = "Stop"
function rd($p){
  $fs = [IO.File]::Open($p, "Open", "Read", "ReadWrite")
  try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
}
foreach ($f in Get-ChildItem "$env:TEMP\logs" -Filter *.log) { rd $f.FullName | Select-String "x" }'
  assert_script_denied "$script" "function 'rd'" 'built-in alias' 'before a function' 'Verb-Noun' "it deletes: 'rd' in: foreach"
  # Declaring the deletion does not make the name right.
  assert_ps_denied "LOCAL_OFFLOAD_ALLOW_DELETE=1 $(ps_heredoc "$script")" "function 'rd'"
  assert_ps_denied "LOCAL_OFFLOAD_ALLOW_HEAVY=1 $(ps_heredoc "$script")" "function 'rd'"
}

@test "PowerShell: function and filter definitions with any built-in alias name are refused" {
  local s
  for s in 'function global:rd($p) { $p }' 'FUNCTION Script:RM { 1 }' 'filter sort { $_ }' 'function h{1}' 'function r ($x) { $x }' \
    '$a = 1; function gc { 1 }' 'if ($x) { function type($p) { 1 } }' 'function ii { 1 }' 'function % { 1 }' 'function ? { 1 }' \
    'function
  cat { 1 }' 'function <# x #> ls { 1 }'; do
    assert_script_denied "$s" 'built-in alias'
  done
  for s in 'function Read-Text($p) { $p }' 'function rdx { 1 }' 'function Get-rd { 1 }' '"function rd { }"' '# function rd { }' \
    'Get-Help function rd' 'function Read-Text($rd, $rm) { $rd }' '$function = "rd"'; do
    assert_script_ok "$s"
  done
}

@test "PowerShell: the embedded alias list holds the whole PowerShell 7 list" {
  local a
  for a in ac cat cd chdir clc clear cli copy cp del diff dir echo erase fl ft foreach gc gci gcm gi group gsv h history icm iex ii irm iwr \
    kill ls man md measure mi mount move mp mv ni nv ogv oh popd ps pushd pwd r rd ren ri rm rmdir rni rp rv sajb sal select set shcm si sl \
    sleep sls sort sp start stz sv tee type where wjb write; do
    assert_ps_denied "\$WORK --cmd 'function $a { 1 }'" "function '$a'"
  done
}

@test "PowerShell: deletion commands in command position are refused" {
  local s
  for s in 'Remove-Item a.txt' 'remove-item -LiteralPath "a b" -Recurse' 'rd x' 'rm x' 'del x' 'ri x' 'erase x' 'RMDIR x' \
    'Get-ChildItem *.log | Remove-Item' 'gci|ri' 'gci | % { rm $_ }' 'gci | ri {$_.FullName}' '$x = rd y' 'if (Test-Path x) { del x }' \
    'if ($a) { 1 } else { rd x }' 'Test-Path x && rm x' 'cd C:\t; rm x' '& Remove-Item x' "& 'rm' x" '. "del" x' '$(rm x)' '"done: $(rm x)"' \
    '@"
now $(rd x)
"@' 'foreach ($f in $l) {
  rd $f
}' 'try { 1 } finally { Remove-Item x }' 'Get-Item x |
  Remove-Item' 'Microsoft.PowerShell.Management\Remove-Item x' 'return rm x' '[void](rd x)' '@(rd x)' \
    '[IO.File]::Delete("x")' '[System.IO.Directory]::Delete($d, $true)' '(Get-Item x).Delete()' '$f.Delete()' '$_.Directory.delete($true)' \
    '$a[0].Delete()' 'gci | % Delete' 'gci | ForEach-Object -MemberName Delete' \
    '[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile("x")' 'cmd /c del x' 'cmd.exe /c "rd /s /q x"' 'cmd /c "cd x && del y"' \
    "Write-Output 'it''s'; rd x" '<# note #> rd x' 'Write-Output a `
  b; rm x' 'rd "a", "b"' "\$h = @{ a = rd x }"; do
    assert_script_denied "$s" 'LOCAL_OFFLOAD_ALLOW_DELETE=1' 'Only when the task itself calls for'
  done
}

@test "PowerShell: LOCAL_OFFLOAD_ALLOW_DELETE=1 at the start of the command declares the deletion" {
  local d='LOCAL_OFFLOAD_ALLOW_DELETE=1 '
  assert_allowed "$d$(ps_inline 'Remove-Item a.txt')"
  assert_allowed "  $d$(ps_heredoc 'rd x; [IO.File]::Delete("y")')"
  assert_allowed "LOCAL_OFFLOAD_ALLOW_PROXY_READ=1 $d$(ps_inline 'Remove-Item a.txt')"
  assert_ps_denied "cd app && $d$(ps_inline 'Remove-Item a.txt')"
  assert_ps_denied "LOCAL_OFFLOAD_ALLOW_HEAVY=1 $(ps_inline 'Remove-Item a.txt')"
  assert_ps_denied "LOCAL_OFFLOAD_ALLOW_DELETE=0 $(ps_inline 'Remove-Item a.txt')"
  # It declares a deletion, not heavy work.
  assert_denied "${d}npm run build"
}

@test "PowerShell: names in strings, comments, paths, parameters and other programs' arguments pass" {
  local s
  for s in 'docker run --rm alpine' 'npm rm left-pad' 'git rm x' 'git -C C:\x rm --cached y' 'Write-Output "rm x; rd y"' "'del x'" \
    '# rm x' 'Get-ChildItem # then: rm x' '<# rm x
rd y #>
Get-Date' 'Get-Content C:\rd\del\rm.txt' 'cd C:\t\rm' 'Get-Command rm' 'Get-Alias rd, del' 'Get-Help Remove-Item' '$rm = 1; $rm' '$x.rm' \
    'Get-Thing -rm -del:$true' '@{ rm = 1; del = 2 }' '@{
  rm = 1
  rd = 2
}' "switch (\$x) { del { 1 } 'rm' { 2 } rd { 3 } }" 'Remove-ItemProperty HKCU:\x y' 'Remove-Variable x' 'npm run del' "@'
rm x
rd y
'@" '@"
rm x "quoted" rd y
"@' 'Select-String "\.Delete\(" *.cs' '$x.Deleted' '$x.DeleteBehavior' '"rm: `$(rm x)"' '"a `" ; rm x"' "'it''s ; rm x'" \
    'Write-Output `
  rm' 'cmd /c "echo del"' 'cmd /c dir' 'node rm.js' '${rm}' '$env:rm' 'Write-Output a,
  rm' 'function Read-Text($p) { Get-Content -Raw $p }' 'Write-Output a 2>&1' '.\rm-old.ps1'; do
    assert_script_ok "$s"
  done
}

@test "PowerShell: deletion words in the Bash command outside the payload pass" {
  assert_allowed 'rm -rf /tmp/x'
  assert_allowed 'rm a; rmdir b && $WORK --cmd "Get-Date" && rm c'
  assert_allowed "\$WORK --cmd - <<'PS'
Get-Date
PS
rm -f /tmp/out"
  assert_allowed "cat > x.ps1 <<'PS'
Remove-Item x
PS"
  assert_allowed "cat > notes <<'E'; \$WORK --cmd 'Get-Date'
rm x
E"
  assert_allowed "echo \"\\\$WORK --cmd 'rm x'\""
  assert_allowed "git commit -m \"docs: \$WORK --cmd 'Remove-Item x'\""
  assert_allowed "grep -rn -- --cmd docs; rm x"
  assert_allowed '$WORK typecheck; rm x'
}

@test "PowerShell: every way of writing the call is read" {
  assert_ps_denied '"$WORK" --cmd "rm x"'
  assert_ps_denied '${WORK} --cmd "rm x"'
  assert_ps_denied '$W --cmd "rm x"'
  assert_ps_denied 'WORK=~/.claude/skills/local-offload/reasoning/work-task.sh; $WORK --cmd "rm x"'
  assert_ps_denied 'bash "$HOME/.claude/skills/local-offload/reasoning/work-task.sh" --cmd "rm x"'
  assert_ps_denied '$WORK --project app --timeout 5 --cmd "rm x"'
  assert_ps_denied 'cd app && timeout 60 $WORK --cmd "rm x" | tail -5'
  assert_ps_denied 'out="$($WORK --cmd "rm x")"'
  assert_ps_denied 'for f in a b; do $WORK --cmd "rm $f"; done'
  assert_ps_denied '$WORK --cmd Get-Date; $WORK --cmd "rm x"'
  assert_ps_denied '$WORK --cmd "Get-ChildItem \$env:TEMP | % { Remove-Item \"\$_\" }"'
  assert_ps_denied '$WORK --cmd "cd $(cygpath x) ; rm x"'
  assert_ps_denied "\$WORK --cmd 'Get-Date
rm x'"
  assert_ps_denied "cat <<'PS' | \$WORK --cmd -
rm x
PS"
  assert_ps_denied "\$WORK --cmd - <<PS
\\\$x = 1
rm \"\\\$x\"
PS"
  assert_ps_denied "\$WORK --cmd - <<-'PS'
	rm x
	PS"
  assert_ps_denied "\$WORK --cmd - <<<'rm x'"
  assert_ps_denied "\$WORK --cmd - <<'PS'
rm x" # no closing line
  assert_ps_denied "\$WORK --cmd \$'Get-Date\\nrm \\'x\\''"
  assert_ps_denied "\$WORK --cmd 'cd C:\\t\\a; rm x'"
  assert_ps_denied '$WORK --cmd "cd C:\t\a; \"$(basename a\b)\"; rm x"'
  assert_ps_denied "echo 'rm x' | \$WORK --cmd - -NoFlush"
  assert_ps_denied "\$WORK --cmd - <<'A' && \$WORK --cmd - <<'B'
Get-Date
A
rm x
B"
}

@test "PowerShell known gaps: scripts the hook does not see are not inspected" {
  assert_allowed '$WORK --cmd "$script"'
  assert_allowed '$WORK --cmd - < cleanup.ps1'
  assert_allowed "\$WORK --cmd '& C:\\t\\cleanup.ps1'"
  assert_allowed "\$WORK --cmd 'Invoke-Expression \"rm x\"'"
  assert_allowed "\$WORK --cmd 'pwsh -Command \"rm x\"'"
  assert_allowed "ssh example.com 'pwsh -c \"rm x\"'"
}

# Assert the guard refuses a direct working-side command (any reason).
assert_refused() {
  run guard "$1"
  [ "$status" -eq 0 ] || { echo "status $status for: $1"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = deny ] \
    || { echo "not denied: $1 -> '$output'"; return 1; }
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *"direct use of the working side"* ]] \
    || { echo "wrong reason for: $1 -> $output"; return 1; }
}

@test "denied: direct ssh/scp/sftp to the working side" {
  assert_refused 'ssh working-side echo hi'
  assert_refused 'ssh -o BatchMode=yes working-side true'
  assert_refused 'timeout 10 ssh working-side "echo ok"'
  assert_refused 'sudo ssh working-side true'
  assert_refused 'scp file.txt working-side:AppData/Local/Temp/'
  assert_refused 'scp working-side:D:/x/y.png .'
  assert_refused 'sftp working-side'
  assert_refused 'ssh -p 2222 yuanyq@127.0.0.1'
  assert_refused 'ssh -p2222 127.0.0.1'
  assert_refused 'ssh -o Port=2222 127.0.0.1'
  assert_refused 'ssh localhost:2222'
  assert_refused 'ssh 100.100.1.1'
  assert_refused "bash -c 'ssh working-side true'"
  assert_refused "eval 'scp file.txt working-side:/tmp/'"
  assert_refused 'LOCAL_OFFLOAD_ALLOW_HEAVY=1 ssh working-side true'
}

@test "denied: direct ssh behind shell keywords and wrappers" {
  assert_refused 'until ssh working-side true; do sleep 5; done'
  assert_refused 'while ! ssh working-side true; do sleep 5; done'
  assert_refused 'if ssh working-side true; then echo up; fi'
  assert_refused '! ssh working-side true'
  assert_refused '{ ssh working-side true; }'
  assert_refused 'for i in 1 2; do ssh working-side true; done'
  assert_refused 'if true; then scp a working-side:b; fi'
  assert_refused 'echo "$(ssh working-side hostname)"'
  assert_refused 'FOO=1 env BAR=2 nohup ssh working-side true'
}

@test "denied: the working side as HostName, jump host or URL, and the bridge port" {
  assert_refused 'ssh u@working-side'
  assert_refused 'ssh -o HostName=working-side box'
  assert_refused 'ssh -J working-side box'
  assert_refused 'ssh -J a,u@working-side:22 box'
  assert_refused 'ssh -oProxyJump=working-side box'
  assert_refused "ssh -o 'ProxyCommand=ssh -W %h:%p working-side' box"
  assert_refused 'ssh ssh://u@working-side:22'
  assert_refused 'ssh ssh://127.0.0.1:2222'
  assert_refused 'sftp sftp://working-side/x'
  assert_refused 'scp scp://u@127.0.0.1:2222/x .'
  assert_refused 'scp -P 2222 a u@localhost:b'
  assert_refused 'scp a b u@working-side:c'
  assert_refused 'ssh 127.0.0.1 -p 2222 true'
  assert_refused 'ssh -Np 2222 127.0.0.1'
  assert_refused 'ssh -o "Port 2222" 127.0.0.1'
  assert_refused 'ssh -p 2222 -o HostName=127.0.0.1 box'
  assert_refused 'ssh-keyscan -p 2222 127.0.0.1'
  assert_refused 'ssh-copy-id -i key.pub working-side'
}

@test "denied: direct ssh in nested shell text" {
  assert_refused "bash -c 'until ssh working-side true; do sleep 1; done'"
  assert_refused "bash -lc 'cd /x && scp a working-side:b'"
  assert_refused "bash -o pipefail -c 'ssh working-side true | cat'"
  assert_refused "sh -c \"bash -c 'ssh working-side true'\""
  assert_refused 'eval ssh working-side true'
  assert_refused "ssh other-host true; bash -c 'true'; ssh working-side true"
}

@test "allowed: ssh to other hosts, and words that are not its host" {
  assert_allowed 'ssh -p 2222 git@example.com'
  assert_allowed 'ssh ssh://git@example.com:2222'
  assert_allowed 'scp -P 2222 a example.com:b'
  assert_allowed 'ssh 127.0.0.1 true'
  assert_allowed 'ssh other-host cat working-side'
  assert_allowed 'ssh other-host grep -p 2222 127.0.0.1'
  assert_allowed 'ssh -i ~/.ssh/working-side other-host'
  assert_allowed 'scp ./working-side other-host:x'
  assert_allowed 'command -v ssh'
  assert_allowed 'ssh -V'
  assert_allowed 'bash -c "grep ssh working-side docs"'
  assert_allowed "bash -c 'ssh other-host true'"
  assert_allowed "bash run.sh -c 'ssh working-side'"
  assert_allowed 'git commit -m "ssh working-side is refused"'
  assert_allowed 'ssh 100.10.1.1'
}

@test "Tailscale addresses: refused, allowed with the prefix; the working side never is" {
  assert_refused 'ssh u@100.64.0.1 true'
  assert_refused 'scp a 100.127.1.1:b'
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1* ]]
  assert_allowed 'LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 ssh u@100.64.0.1 true'
  assert_refused 'LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 ssh working-side true'
  assert_refused 'LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 ssh -p 2222 127.0.0.1'
  assert_refused 'LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1 ssh 100.64.0.1; ssh working-side true'
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" != *LOCAL_OFFLOAD_ALLOW_DIRECT_SSH* ]]
}

@test "the alias and the bridge port come from reasoning.env" {
  export LOCAL_OFFLOAD_ENV="$BATS_TEST_TMPDIR/reasoning.env"
  printf '%s\n' WORK_ALIAS=winbox WORK_SSH_PORT=2242 >"$LOCAL_OFFLOAD_ENV"
  assert_refused 'ssh winbox true'
  assert_refused 'ssh -p 2242 127.0.0.1'
  assert_allowed 'ssh -p 2222 127.0.0.1'
}

@test "allowed: \$WORK and a plain mention of the working side" {
  assert_allowed "\$WORK --cmd 'Get-ChildItem'"
  assert_allowed 'grep -rn working-side docs'
  assert_allowed 'ssh other-host echo ok'
  assert_allowed 'cat ~/.ssh/config'
}

@test "PowerShell: a 60 KB script finishes within 40 x GUARD_TIME_LIMIT_MS (default 2 s), best of 3" {
  local body limit=$((${GUARD_TIME_LIMIT_MS:-50} * 40))
  body="$(for ((i = 0; i < 1000; i++)); do echo "\$x$i = Get-Content \"C:\\t\\$i.txt\" | Where-Object { \$_ -ne 'a' }"; done)"
  best_of_3 "$(ps_heredoc "$body
rm x")"
  ((BEST_MS < limit)) || { echo "took $BEST_MS ms (limit $limit)"; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$OUT")" = deny ] || { echo "not denied"; return 1; }
}
