#!/usr/bin/env bats
# setup-claude.sh: the browser MCP entry and the four hooks in ~/.claude/settings.json.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  setup_fake_env
  SETUP="$REASONING_DIR/setup-claude.sh"
  SETTINGS="$HOME/.claude/settings.json"
  # Nothing listens on the CDP port, so the reachability check only warns.
  export CDP_PORT=1
  # Fake claude, npm and chrome-devtools-mcp: the MCP part needs nothing real.
  export FAKE_CLAUDE_LOG="$BATS_TEST_TMPDIR/claude.log"
  cat >"$BATS_TEST_TMPDIR/bin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_CLAUDE_LOG"
[[ "$1 $2" != "plugin ${FAKE_PLUGIN_FAILS:-none}" ]] || { echo "unknown command"; exit 1; }
SH
  printf '#!/usr/bin/env bash\necho "npm must not run" >&2; exit 1\n' >"$BATS_TEST_TMPDIR/bin/npm"
  printf '#!/usr/bin/env bash\necho 1.0.0\n' >"$BATS_TEST_TMPDIR/bin/chrome-devtools-mcp"
  chmod +x "$BATS_TEST_TMPDIR/bin/"{claude,npm,chrome-devtools-mcp}
}

HOOKS='$HOME/.claude/skills/local-offload/reasoning/hooks'

# hook_entry <event> <script>: the JSON of every hook command for that script in <event>.
hook_entries() {
  jq -c --arg e "$1" --arg s "$2" \
    '[.hooks[$e][]? | . as $g | .hooks[] | select(.command | contains($s)) | {matcher: $g.matcher, command, timeout, type}]' "$SETTINGS"
}

@test "the first run registers the six hooks with the marker and the installed path" {
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ "$(hook_entries PreToolUse guard-bash.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/guard-bash.sh\" #local-offload" '[{matcher:"Bash",command:$c,timeout:10,type:"command"}]')" ]
  [ "$(hook_entries PreToolUse guard-chrome.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/guard-chrome.sh\" #local-offload" '[{matcher:"^mcp__chrome-devtools__.*$",command:$c,timeout:60,type:"command"}]')" ]
  [ "$(hook_entries PreToolUse guard-private.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/guard-private.sh\" #local-offload" '[{matcher:"Bash|Read|Grep|Edit|Write",command:$c,timeout:10,type:"command"}]')" ]
  [ "$(hook_entries SessionStart session-start.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/session-start.sh\" #local-offload" '[{matcher:null,command:$c,timeout:5,type:"command"}]')" ]
  [ "$(hook_entries WorktreeCreate worktree-create.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/worktree-create.sh\" #local-offload" '[{matcher:null,command:$c,timeout:60,type:"command"}]')" ]
  [ "$(hook_entries WorktreeRemove worktree-remove.sh)" = \
    "$(jq -cn --arg c "\"$HOOKS/worktree-remove.sh\" #local-offload" '[{matcher:null,command:$c,timeout:60,type:"command"}]')" ]
  [ "$(jq '[.. | .command? // empty | select(endswith(" #local-offload"))] | length' "$SETTINGS")" -eq 6 ]
}

@test "a second run leaves settings.json byte-identical and makes no backup" {
  run "$SETUP"
  [ "$status" -eq 0 ]
  cp "$SETTINGS" "$BATS_TEST_TMPDIR/first.json"
  run "$SETUP"
  [ "$status" -eq 0 ]
  cmp "$SETTINGS" "$BATS_TEST_TMPDIR/first.json"
  [[ "$output" == *"hooks already registered"* ]]
  [ -z "$(find "$HOME/.claude" -name 'settings.json.local-offload-bak-*')" ]
}

@test "an unrelated SessionEnd hook and other settings are kept" {
  mkdir -p "$HOME/.claude"
  cat >"$SETTINGS" <<'JSON'
{
  "hooks": {
    "SessionEnd": [
      { "hooks": [ { "type": "command", "command": "nohup setsid /opt/backup/backup.sh >>\"$HOME/x.log\" 2>&1 </dev/null &" } ] }
    ],
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "/opt/my-bash-hook.sh" } ] }
    ]
  },
  "theme": "auto"
}
JSON
  before="$(jq -S '{e: .hooks.SessionEnd, t: .theme}' "$SETTINGS")"
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ "$(jq -S '{e: .hooks.SessionEnd, t: .theme}' "$SETTINGS")" = "$before" ]
  [ "$(hook_entries PreToolUse my-bash-hook.sh | jq -r '.[0].command')" = /opt/my-bash-hook.sh ]
  [ "$(hook_entries PreToolUse guard-bash.sh | jq length)" -eq 1 ]
  # The replaced file is kept next to it, and the script says where.
  backup="$(find "$HOME/.claude" -name 'settings.json.local-offload-bak-*')"
  [ -n "$backup" ]
  [[ "$output" == *"$backup"* ]]
  [ "$(jq -S '{e: .hooks.SessionEnd, t: .theme}' "$backup")" = "$before" ]
}

@test "a stale #local-offload entry with an old path is replaced" {
  mkdir -p "$HOME/.claude"
  jq -n '{hooks: {
    PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: "/old/dev/reasoning/hooks/guard-bash.sh #local-offload"}]}],
    SessionStart: [{hooks: [{type: "command", command: "/old/dev/reasoning/hooks/session-start.sh #local-offload", timeout: 30}]}]
  }}' >"$SETTINGS"
  run "$SETUP"
  [ "$status" -eq 0 ]
  ! grep -q /old/dev "$SETTINGS"
  [ "$(jq '.hooks.PreToolUse | length' "$SETTINGS")" -eq 3 ]
  [ "$(jq '.hooks.SessionStart | length' "$SETTINGS")" -eq 1 ]
  [ "$(hook_entries SessionStart session-start.sh | jq -r '.[0].timeout')" -eq 5 ]
}

@test "settings.json that is not valid JSON is left alone and the script fails" {
  mkdir -p "$HOME/.claude"
  printf '{ "hooks": ' >"$SETTINGS"
  run "$SETUP"
  [ "$status" -ne 0 ]
  [ "$(cat "$SETTINGS")" = '{ "hooks": ' ]
}

@test "the MCP server is registered through the claude CLI" {
  run "$SETUP"
  [ "$status" -eq 0 ]
  grep -q '^mcp add-json -s user chrome-devtools ' "$FAKE_CLAUDE_LOG"
}

@test "setup-mcp.sh still works: it says it is deprecated and runs setup-claude.sh" {
  run "$REASONING_DIR/setup-mcp.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"setup-claude.sh"* ]]
  [ "$(hook_entries SessionStart session-start.sh | jq length)" -eq 1 ]
}

@test "a user hook sharing a matcher group with a #local-offload entry stays; only it is left there" {
  mkdir -p "$HOME/.claude"
  jq -n '{hooks: {PreToolUse: [{matcher: "Bash", hooks: [
    {type: "command", command: "/opt/my-bash-hook.sh"},
    {type: "command", command: "/old/hooks/guard-bash.sh #local-offload"}]}]}}' >"$SETTINGS"
  run "$SETUP"
  [ "$status" -eq 0 ]
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.hooks.PreToolUse[0]' "$SETTINGS")" = \
    '{"matcher":"Bash","hooks":[{"type":"command","command":"/opt/my-bash-hook.sh"}]}' ]
  [ "$(hook_entries PreToolUse guard-bash.sh | jq length)" -eq 1 ]
  ! grep -q /old/hooks "$SETTINGS"
}

@test "a symlinked settings.json stays a symlink; its target is updated" {
  mkdir -p "$HOME/.claude" "$BATS_TEST_TMPDIR/dotfiles"
  echo '{"theme":"auto"}' >"$BATS_TEST_TMPDIR/dotfiles/settings.json"
  ln -s "$BATS_TEST_TMPDIR/dotfiles/settings.json" "$SETTINGS"
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ -L "$SETTINGS" ]
  [ "$(hook_entries SessionStart session-start.sh | jq length)" -eq 1 ]
  [ "$(jq -r .theme "$BATS_TEST_TMPDIR/dotfiles/settings.json")" = auto ]
}

@test "--remove drops every #local-offload entry, keeps the rest, and makes a backup" {
  mkdir -p "$HOME/.claude"
  jq -n '{theme: "auto", hooks: {
    PreToolUse: [{matcher: "Bash", hooks: [
      {type: "command", command: "/opt/my-bash-hook.sh"},
      {type: "command", command: "/old/hooks/guard-bash.sh #local-offload"}]}],
    SessionEnd: [{hooks: [{type: "command", command: "/opt/end.sh"}]}]}}' >"$SETTINGS"
  run "$SETUP"
  [ "$status" -eq 0 ]
  rm -f "$HOME"/.claude/settings.json.local-offload-bak-*
  before="$(cat "$SETTINGS")"
  run "$SETUP" --remove
  [ "$status" -eq 0 ]
  ! grep -q '#local-offload' "$SETTINGS"
  [ "$(jq -c '.hooks.PreToolUse' "$SETTINGS")" = \
    '[{"matcher":"Bash","hooks":[{"type":"command","command":"/opt/my-bash-hook.sh"}]}]' ]
  [ "$(jq -c '.hooks.SessionEnd' "$SETTINGS")" = '[{"hooks":[{"type":"command","command":"/opt/end.sh"}]}]' ]
  [ "$(jq 'has("SessionStart")' <<<"$(jq .hooks "$SETTINGS")")" = false ]
  [ "$(jq -r .theme "$SETTINGS")" = auto ]
  backup="$(find "$HOME/.claude" -name 'settings.json.local-offload-bak-*')"
  [ -n "$backup" ]
  [[ "$output" == *"$backup"* ]]
  [ "$(cat "$backup")" = "$before" ]
  # It does not touch the MCP server.
  ! grep -q 'mcp remove' "$FAKE_CLAUDE_LOG"
}

@test "--remove with nothing to remove changes nothing and makes no backup" {
  run "$SETUP" --remove
  [ "$status" -eq 0 ]
  [ ! -e "$SETTINGS" ]
  mkdir -p "$HOME/.claude"
  echo '{"theme":"auto"}' >"$SETTINGS"
  run "$SETUP" --remove
  [ "$status" -eq 0 ]
  [[ "$output" == *"No local-offload hooks"* ]]
  [ "$(cat "$SETTINGS")" = '{"theme":"auto"}' ]
  [ -z "$(find "$HOME/.claude" -name 'settings.json.local-offload-bak-*')" ]
}

@test "--remove works without the claude CLI" {
  run "$SETUP"
  rm -f "$BATS_TEST_TMPDIR/bin/claude" "$BATS_TEST_TMPDIR/bin/npm"
  PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" run "$SETUP" --remove
  [ "$status" -eq 0 ]
  ! grep -q '#local-offload' "$SETTINGS"
}

# ~/.claude.json holding the MCP entry setup-claude.sh wants, as `claude mcp add-json` would.
seed_mcp_entry() {
  jq -n --arg cmd "$BATS_TEST_TMPDIR/bin/chrome-devtools-mcp" '{mcpServers: {"chrome-devtools": {
    type: "stdio", command: $cmd,
    args: ["--browserUrl", "http://127.0.0.1:1", "--usageStatistics=false", "--performanceCrux=false",
           "--screenshotFormat", "jpeg", "--screenshotMaxWidth", "1280"],
    env: {CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS: "1"}}}}' >"$HOME/.claude.json"
}

@test "CLAUDE_RESTART=needed after a change, not-needed when nothing changed" {
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = CLAUDE_RESTART=needed ]
  seed_mcp_entry
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = CLAUDE_RESTART=not-needed ]
}

@test "the claude shell wrapper is sourced from ~/.bashrc once, and --remove takes it out" {
  echo 'export KEEP=1' >"$HOME/.bashrc"
  run "$SETUP"
  run "$SETUP"
  [ "$(grep -c '^# >>> local-offload claude relaunch >>>$' "$HOME/.bashrc")" -eq 1 ]
  grep -q 'reasoning/shell/claude-relaunch.bash' "$HOME/.bashrc"
  run "$SETUP" --remove
  [ "$status" -eq 0 ]
  ! grep -q 'local-offload' "$HOME/.bashrc"
  grep -qx 'export KEEP=1' "$HOME/.bashrc"
}

@test "--no-shell-wrapper leaves ~/.bashrc alone" {
  run "$SETUP" --no-shell-wrapper
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.bashrc" ]
}

@test "a plain re-run keeps the last run's choices" {
  run "$SETUP" --no-shell-wrapper --name browser
  [ "$status" -eq 0 ]
  run "$SETUP"
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.bashrc" ]
  [[ "$output" == *"'browser'"* ]]
  run "$SETUP" --shell-wrapper
  grep -q 'claude-relaunch.bash' "$HOME/.bashrc"
}

PLUGIN=local-offload-worktrees@local-offload
installed_plugin_dir() { mkdir -p "$HOME/.claude/skills/local-offload/reasoning/claude-plugin"; }

@test "the worktree plugin is installed from the installed skill, once" {
  installed_plugin_dir
  run "$SETUP"
  [ "$status" -eq 0 ]
  grep -qxF "plugin marketplace add $HOME/.claude/skills/local-offload/reasoning/claude-plugin" "$FAKE_CLAUDE_LOG"
  grep -qxF "plugin install $PLUGIN --scope user" "$FAKE_CLAUDE_LOG"
  jq --arg p "$PLUGIN" '.enabledPlugins[$p] = true' "$SETTINGS" >"$SETTINGS.new" && mv "$SETTINGS.new" "$SETTINGS"
  seed_mcp_entry
  : >"$FAKE_CLAUDE_LOG"
  run "$SETUP"
  [ "${lines[-1]}" = CLAUDE_RESTART=not-needed ]
  run ! grep -q '^plugin' "$FAKE_CLAUDE_LOG"
}

@test "a plugin the user disabled stays disabled" {
  installed_plugin_dir
  jq -n --arg p "$PLUGIN" '{enabledPlugins: {($p): false}}' >"$SETTINGS"
  run "$SETUP"
  [ "$status" -eq 0 ]
  run ! grep -q '^plugin' "$FAKE_CLAUDE_LOG"
  [ "$(jq --arg p "$PLUGIN" '.enabledPlugins[$p]' "$SETTINGS")" = false ]
}

@test "a claude that cannot install the plugin only warns; the hooks are registered" {
  installed_plugin_dir
  FAKE_PLUGIN_FAILS=marketplace run "$SETUP"
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not install the plugin"*"unknown command"* ]]
  [ "$(hook_entries WorktreeRemove worktree-remove.sh | jq length)" -eq 1 ]
}

@test "--remove uninstalls the plugin" {
  mkdir -p "$HOME/.claude"
  jq -n --arg p "$PLUGIN" '{enabledPlugins: {($p): true}}' >"$SETTINGS"
  run "$SETUP" --remove
  [ "$status" -eq 0 ]
  grep -qxF "plugin uninstall $PLUGIN" "$FAKE_CLAUDE_LOG"
  grep -qxF "plugin marketplace remove local-offload" "$FAKE_CLAUDE_LOG"
}
