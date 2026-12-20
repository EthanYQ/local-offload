#!/usr/bin/env bash
# Claude Code PreToolUse hook (matcher: Bash|Read|Grep|Edit|Write) for the reasoning side.
#
# The network proxy of either side is private (higher tier than other machine facts): the
# agent reads or changes it only after the user allowed it. This hook denies:
#   Read, Edit, Write  a file named proxy.url
#   Grep               a path that is proxy.url or a folder holding it
#                      (~/.config/local-offload, %USERPROFILE%\.local-offload)
#   Bash               a command that names proxy.url, globs those folders, or prints proxy
#                      settings ($https_proxy, $env:HTTP_PROXY, printenv ... proxy,
#                      git config ... proxy, npm config get proxy)
# The state alone is not private: reasoning/proxy.sh status, working/proxy.ps1 status and the
# probes print direct / set / invalid and are allowed.
# Escape hatch, only after the user said yes: a Bash command that starts with
# "LOCAL_OFFLOAD_ALLOW_PROXY_READ=1 ".
#   deny:  prints {"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny",...}}
#   allow: prints nothing
# Always exits 0; any internal error (no jq, bad JSON) allows.

deny() {
  jq -cn --arg r "local-offload: $1 The network proxy details of both sides are private. Do not read, print or change them, and never copy them (or other network details: proxy, hosts, IP addresses, ports) into Linear, dev-note, commits, notes.md or replies, unless the user allowed it. For the state, run reasoning/proxy.sh status (reasoning side) or \$WORK --cmd 'pwsh -NoProfile -File <skill>\\working\\proxy.ps1 status' (working side). With the user's explicit OK, start the Bash command with LOCAL_OFFLOAD_ALLOW_PROXY_READ=1." \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

main() {
  command -v jq >/dev/null || return 0
  local input tool path cmd
  input=$(cat) || return 0
  tool=$(jq -r '.tool_name // empty' <<<"$input" 2>/dev/null) || return 0
  shopt -s nocasematch
  case "$tool" in
    Read | Edit | Write)
      path=$(jq -r '.tool_input.file_path // empty' <<<"$input" 2>/dev/null) || return 0
      [[ $path =~ (^|[/\\])proxy\.url$ ]] && deny "Reading or changing $path needs the user's permission."
      ;;
    Grep)
      path=$(jq -r '[.tool_input.path // "", .tool_input.glob // ""] | join(" ")' <<<"$input" 2>/dev/null) || return 0
      [[ $path =~ proxy\.url ]] && deny "Searching the proxy file needs the user's permission."
      [[ $path =~ (\.config/local-offload|\.local-offload)[/\\]*($|[[:space:]]) ]] &&
        deny "That folder holds the proxy file; search a narrower path."
      ;;
    Bash)
      cmd=$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null) || return 0
      [[ $cmd =~ ^[[:space:]]*LOCAL_OFFLOAD_ALLOW_PROXY_READ=1[[:space:]] ]] && return 0
      [[ $cmd =~ proxy\.url ]] && deny "That command names the proxy file."
      [[ $cmd =~ (\.config/local-offload|\.local-offload)[/\\]+\* ]] &&
        deny "That command globs the folder that holds the proxy file."
      [[ $cmd =~ \$(\{|env:)?(https?|all|no)_proxy ]] && deny "That command expands a proxy variable."
      # Within one shell line: a newline ends the command these rules look into.
      local stop=$'[^;&|\n]*' line=$'[^;&\n]*'
      [[ $cmd =~ (printenv|Get-ChildItem[[:space:]]+env:|ls[[:space:]]+env:|dir[[:space:]]+env:)${line}proxy ]] &&
        deny "That command prints a proxy variable."
      [[ $cmd =~ git[[:space:]]${stop}config${stop}proxy ]] && deny "That command reads git's proxy setting."
      [[ $cmd =~ npm[[:space:]]${stop}config[[:space:]]+(get|list|ls)${stop}proxy ]] && deny "That command reads npm's proxy setting."
      ;;
  esac
  return 0
}

main
exit 0
