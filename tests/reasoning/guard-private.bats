#!/usr/bin/env bats
# guard-private.sh: PreToolUse hook that keeps the proxy details private.

bats_require_minimum_version 1.5.0

load helpers

setup() { GUARD="$REASONING_DIR/hooks/guard-private.sh"; }

# guard <tool name> <tool_input JSON>
guard() {
  jq -n --arg t "$1" --argjson i "$2" '{tool_name:$t,tool_input:$i,session_id:"s",cwd:"/tmp"}' | "$GUARD"
}
denied() { [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = deny ]; }
bash_cmd() { guard Bash "$(jq -cn --arg c "$1" '{command:$c}')"; }

@test "Read, Edit and Write of proxy.url are denied" {
  for tool in Read Edit Write; do
    run guard "$tool" '{"file_path":"/root/.config/local-offload/proxy.url"}'
    [ "$status" -eq 0 ]
    denied
  done
  run guard Read '{"file_path":"C:\\Users\\u\\.local-offload\\PROXY.URL"}'
  denied
}

@test "Read of other files is allowed" {
  for path in /root/.config/local-offload/reasoning.env /repo/reasoning/proxy.sh /repo/working/proxy.ps1 /x/my-proxy.url.md; do
    run guard Read "$(jq -cn --arg p "$path" '{file_path:$p}')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "Grep over the proxy file or its folders is denied, elsewhere allowed" {
  run guard Grep '{"pattern":"x","path":"/root/.config/local-offload"}'
  denied
  run guard Grep '{"pattern":"x","path":"/root/.config/local-offload/"}'
  denied
  run guard Grep '{"pattern":"x","glob":"proxy.url"}'
  denied
  run guard Grep '{"pattern":"x","path":"/root/dev/local-offload/reasoning"}'
  [ -z "$output" ]
}

@test "Bash commands that read proxy details are denied" {
  local cmds=(
    'cat ~/.config/local-offload/proxy.url'
    "\$WORK --cmd 'Get-Content \$env:USERPROFILE\\.local-offload\\proxy.url'"
    'head ~/.config/local-offload/*'
    'echo $https_proxy'
    'echo "${HTTPS_PROXY}"'
    "\$WORK --cmd 'echo \$env:HTTP_PROXY'"
    'printenv | grep -i proxy'
    'git config --global --get http.proxy'
    'npm config get https-proxy'
    $'cd /repo\ngit config --global --get http.proxy'
    $'ls\nprintenv | grep -i proxy'
  )
  local c
  for c in "${cmds[@]}"; do
    run bash_cmd "$c"
    [ "$status" -eq 0 ]
    denied || { echo "not denied: $c"; return 1; }
  done
}

@test "Bash commands about the state, and unrelated ones, are allowed" {
  local cmds=(
    'reasoning/proxy.sh status'
    "\$WORK --cmd 'pwsh -NoProfile -File C:\\skill\\working\\proxy.ps1 status'"
    'reasoning/probe.sh'
    'ls ~/.config/local-offload'
    'git status'
    'grep -n proxy_apply reasoning/common.sh'
    $'git branch --show-current\npython3 - <<\'EOF\'\nconfig = read()\nprint(proxy_state)\nEOF'
    $'npm run build\necho "config get ok"\necho proxy'
  )
  local c
  for c in "${cmds[@]}"; do
    run bash_cmd "$c"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "denied: $c"; return 1; }
  done
}

@test "the escape hatch allows a command the user approved" {
  run bash_cmd 'LOCAL_OFFLOAD_ALLOW_PROXY_READ=1 cat ~/.config/local-offload/proxy.url'
  [ -z "$output" ]
}

@test "bad input allows" {
  run bash -c "echo 'not json' | '$GUARD'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
