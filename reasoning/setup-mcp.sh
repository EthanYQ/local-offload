#!/usr/bin/env bash
# Idempotently register a browser MCP server that drives the working side's GPU Chrome
# through the tunnelled CDP port. No browser is ever downloaded onto this host.
#
#   setup-mcp.sh [--name chrome-devtools] [--scope user|project|local] [--update]
#
# Uses chrome-devtools-mcp (puppeteer-core, no bundled Chromium, native
# --browserUrl support). It is installed globally once so Claude Code does not
# pay an `npx` cold start on every session. --update reinstalls the latest.
# --scope project writes $REASONING_PROJECT/.mcp.json (shared with the repo);
# the default, user, writes ~/.claude.json and applies to every project.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
augment_path

NAME=chrome-devtools
SCOPE=user
UPDATE=0
PKG=chrome-devtools-mcp

usage() { sed -n '2,11s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }
while (($#)); do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --scope) SCOPE="$2"; shift 2 ;;
    --update) UPDATE=1; shift ;;
    -h|--help) usage 0 ;;
    *) err "Unknown argument: $1"; usage ;;
  esac
done
[[ "$SCOPE" =~ ^(user|project|local)$ ]] || die "--scope must be user, project or local."

command -v claude >/dev/null || die "claude CLI not found on PATH."
command -v npm >/dev/null || die "npm not found on PATH."
command -v jq >/dev/null || die "jq not found (apt-get install -y jq)."

# Never let any package pull a browser onto this small host.
export PUPPETEER_SKIP_DOWNLOAD=1 PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=1 PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1

# ------------------------------------------------------------------ install
bin="$(command -v "$PKG" || true)"
if [[ -z "$bin" || $UPDATE -eq 1 ]]; then
  info "Installing $PKG globally (no browser download)..."
  npm install -g --no-fund --no-audit "$PKG@latest" >/dev/null
  hash -r
  bin="$(command -v "$PKG")" || die "$PKG installed but not on PATH (check 'npm prefix -g')."
  ok "Installed $PKG $("$bin" --version 2>/dev/null)"
else
  ok "$PKG already installed: $bin ($("$bin" --version 2>/dev/null))"
fi

# ------------------------------------------------------------------ register
desired="$(jq -cn --arg cmd "$bin" --arg url "http://127.0.0.1:$CDP_PORT" '{
  type: "stdio",
  command: $cmd,
  args: [
    "--browserUrl", $url,
    "--usageStatistics=false",
    "--performanceCrux=false",
    "--screenshotFormat", "jpeg",
    "--screenshotMaxWidth", "1280"
  ],
  env: { CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS: "1" }
}')"

config_file() {
  case "$SCOPE" in
    user|local) echo "$HOME/.claude.json" ;;
    project) [[ -n "$REASONING_PROJECT" ]] || die "--scope project needs REASONING_PROJECT (setup-ssh-alias.sh --remote-project)."
             echo "$REASONING_PROJECT/.mcp.json" ;;
  esac
}

current_entry() {
  local file; file="$(config_file)"
  [[ -f "$file" ]] || return 0
  case "$SCOPE" in
    user|project) jq -c --arg n "$NAME" '.mcpServers[$n] // empty' "$file" ;;
    local) jq -c --arg n "$NAME" --arg p "$PWD" '.projects[$p].mcpServers[$n] // empty' "$file" ;;
  esac
}

normalize() { jq -cS '{type: (.type // "stdio"), command, args, env: (.env // {})}'; }

cd "${REASONING_PROJECT:-$PWD}" 2>/dev/null || true  # working/project scopes key off the cwd
current="$(current_entry)"
if [[ -n "$current" && "$(normalize <<<"$current")" == "$(normalize <<<"$desired")" ]]; then
  ok "MCP server '$NAME' ($SCOPE scope) is already configured."
else
  if [[ -n "$current" ]]; then
    info "Replacing existing '$NAME' ($SCOPE scope) entry."
    claude mcp remove -s "$SCOPE" "$NAME" >/dev/null
  fi
  claude mcp add-json -s "$SCOPE" "$NAME" "$desired" >/dev/null
  ok "Registered MCP server '$NAME' ($SCOPE scope) -> http://127.0.0.1:$CDP_PORT"
fi

# Warn about other browser MCPs that would launch a Chromium on this host.
for file in "$HOME/.claude.json" "${REASONING_PROJECT:+$REASONING_PROJECT/.mcp.json}"; do
  [[ -n "$file" && -f "$file" ]] || continue
  jq -r --arg n "$NAME" '
    [.mcpServers // {}, (.projects // {} | to_entries[] | .value.mcpServers // {})]
    | map(to_entries[]) | .[]
    | select(.key != $n)
    | select((.value.command // "") + " " + ((.value.args // []) | join(" ")) | test("playwright|chrome-devtools-mcp|puppeteer"))
    | .key' "$file" 2>/dev/null | sort -u | while read -r other; do
      warn "Another browser MCP '$other' is configured in $file; it may launch a browser on this host. Consider removing it."
    done
done

# ------------------------------------------------------------------ reachability
if curl -sf -m 5 "http://127.0.0.1:$CDP_PORT/json/version" >/dev/null; then
  ok "CDP endpoint answers on 127.0.0.1:$CDP_PORT."
else
  warn "CDP is not answering on 127.0.0.1:$CDP_PORT yet. Run: reasoning/work-task.sh chrome-start"
fi
echo "Restart Claude Code (or run /mcp) to load '$NAME'."
