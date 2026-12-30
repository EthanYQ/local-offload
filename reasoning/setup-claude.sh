#!/usr/bin/env bash
# Idempotently set up Claude Code on the reasoning side:
# 1. a browser MCP server that drives the working side's GPU Chrome through the tunnelled
#    CDP port (no browser is ever downloaded onto this host);
# 2. the local-offload hooks in ~/.claude/settings.json: PreToolUse Bash -> guard-bash.sh,
#    PreToolUse chrome-devtools MCP -> guard-chrome.sh, PreToolUse Bash|Read|Grep|Edit|Write
#    -> guard-private.sh (the proxy details stay private), SessionStart -> session-start.sh,
#    WorktreeCreate / WorktreeRemove -> worktree-create.sh / worktree-remove.sh (worktrees
#    next to the repository);
# 3. the plugin reasoning/claude-plugin (local-offload-worktrees), loaded in place from the
#    installed skill: it makes the sessions' worktrees with the same scripts and tells Claude
#    Code what they hold, so ExitWorktree removes a clean one at once. A plugin the user
#    disabled stays disabled; without it the two worktree hooks still work;
# 4. a `claude` shell wrapper sourced from ~/.bashrc (reasoning/shell/claude-relaunch.bash),
#    so Claude Code can restart itself in place (reasoning/relaunch-claude.sh).
#
#   setup-claude.sh [--name chrome-devtools] [--scope user|project|local] [--update]
#                   [--no-shell-wrapper | --shell-wrapper]
#   setup-claude.sh --remove
#
# Uses chrome-devtools-mcp (puppeteer-core, no bundled Chromium, native
# --browserUrl support). It is installed globally once so Claude Code does not
# pay an `npx` cold start on every session. --update reinstalls the latest.
# --scope project writes $REASONING_PROJECT/.mcp.json (shared with the repo);
# the default, user, writes ~/.claude.json and applies to every project.
# Hook entries end in " #local-offload"; a re-run replaces exactly those and keeps
# every other hook. A changed settings.json is first copied aside (the path is printed).
# --name, --scope and the wrapper choice are saved next to reasoning.env
# (setup-claude.choices); later runs without them, as self-update.sh makes, reuse them.
# --remove (uninstall) only drops every hook entry ending in " #local-offload", the plugin and
# the shell wrapper, and leaves the MCP server (remove it with: claude mcp remove -s user chrome-devtools).
# The last line is CLAUDE_RESTART=needed when the MCP server, the hooks or the plugin changed (a running
# Claude Code loads them at start), CLAUDE_RESTART=not-needed otherwise.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
augment_path

NAME=chrome-devtools
SCOPE=user
UPDATE=0
REMOVE=0
WRAPPER=1
PKG=chrome-devtools-mcp
changed=0

# The choices of the last run (--name, --scope, --[no-]shell-wrapper), so a plain re-run
# (self-update.sh runs it after every update) keeps them.
CHOICES="${LOCAL_OFFLOAD_ENV%/*}/setup-claude.choices"
if [[ -f "$CHOICES" ]]; then
  while IFS='=' read -r key value; do
    case "$key" in
      NAME) [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] && NAME="$value" ;;
      SCOPE) SCOPE="$value" ;;
      WRAPPER) [[ "$value" =~ ^[01]$ ]] && WRAPPER="$value" ;;
    esac
  done <"$CHOICES"
fi

usage() { sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }
while (($#)); do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --scope) SCOPE="$2"; shift 2 ;;
    --update) UPDATE=1; shift ;;
    --remove) REMOVE=1; shift ;;
    --no-shell-wrapper) WRAPPER=0; shift ;;
    --shell-wrapper) WRAPPER=1; shift ;;
    -h|--help) usage 0 ;;
    *) err "Unknown argument: $1"; usage ;;
  esac
done
[[ "$SCOPE" =~ ^(user|project|local)$ ]] || die "--scope must be user, project or local."
if ((!REMOVE)); then
  mkdir -p "${CHOICES%/*}" && printf 'NAME=%s\nSCOPE=%s\nWRAPPER=%s\n' "$NAME" "$SCOPE" "$WRAPPER" >"$CHOICES" ||
    warn "cannot save these choices to $CHOICES; a plain re-run uses the defaults."
fi

# ------------------------------------------------------------------ hooks
# The commands always point at the installed skill, never at a development checkout.
SETTINGS="$HOME/.claude/settings.json"
HOOKS_DIR="$HOME/.claude/skills/local-offload/reasoning/hooks"
# shellcheck disable=SC2016  # $HOME is expanded by the shell that runs the hook
hook_cmd() { printf '"$HOME/.claude/skills/local-offload/reasoning/hooks/%s" #local-offload' "$1"; }

PLUGIN_ID=local-offload-worktrees@local-offload
PLUGIN_DIR="$HOME/.claude/skills/local-offload/reasoning/claude-plugin"
# plugin_state: true, false (disabled by the user) or null (not installed).
plugin_state() { jq -r --arg id "$PLUGIN_ID" '.enabledPlugins[$id] | tostring' "$SETTINGS" 2>/dev/null || echo null; }

# settings.json as compact JSON ({} when missing or empty); fails on invalid JSON.
read_settings() {
  if [[ -s "$SETTINGS" ]]; then
    jq -c . "$SETTINGS" 2>/dev/null || die "$SETTINGS is not valid JSON; fix it, then re-run (it was not changed)."
  else
    printf '{}'
  fi
}

# jq filter: drop every hook entry ending in " #local-offload", then empty groups and events.
STRIP_OURS='
  def ours: (.command // "") | endswith(" #local-offload");
  def strip: map(.hooks = ((.hooks // []) | map(select(ours | not)))) | map(select(.hooks | length > 0));
  .hooks = ((.hooks // {}) | with_entries(.value |= strip) | with_entries(select(.value | length > 0)))'

# write_settings <current> <desired>: writes <desired> when it differs, after copying the
# old file aside. Returns 1 (writes nothing) when they are equal; dies on a failed write.
write_settings() {
  local current="$1" desired="$2" target backup
  [[ "$(jq -cS . <<<"$current")" != "$(jq -cS . <<<"$desired")" ]] || return 1
  mkdir -p "$(dirname "$SETTINGS")" || die "cannot create $(dirname "$SETTINGS")"
  # Write through a symlinked settings.json: replace its target, keep the link.
  target="$(readlink -f "$SETTINGS")" || target="$SETTINGS"
  if [[ -e "$target" ]]; then
    backup="$target.local-offload-bak-$(date +%Y%m%d-%H%M%S)"
    cp -p "$target" "$backup" || die "cannot back up $target; it was not changed."
    info "Previous settings kept as $backup"
  fi
  tmp="$(mktemp "$target.XXXXXX")" || die "cannot write next to $target"
  trap 'rm -f "$tmp"' EXIT
  printf '%s\n' "$desired" >"$tmp" || die "cannot write $tmp"
  if [[ -e "$target" ]]; then chmod --reference="$target" "$tmp"; fi
  mv -f "$tmp" "$target" || die "cannot replace $target"
}

if ((REMOVE)); then
  command -v jq >/dev/null || die "jq not found (apt-get install -y jq)."
  current="$(read_settings)"
  if [[ ! -e "$SETTINGS" ]] || ! write_settings "$current" "$(jq "has(\"hooks\") as \$had | $STRIP_OURS | if \$had then . else del(.hooks) end" <<<"$current")"; then
    ok "No local-offload hooks in $SETTINGS."
  else
    ok "Removed the local-offload hooks from $SETTINGS. Restart Claude Code."
  fi
  if [[ "$(plugin_state)" =~ ^(true|false)$ ]]; then
    if command -v claude >/dev/null && claude plugin uninstall "$PLUGIN_ID" >/dev/null 2>&1 &&
      claude plugin marketplace remove "${PLUGIN_ID#*@}" >/dev/null 2>&1; then
      ok "Removed the plugin $PLUGIN_ID."
    else
      warn "could not remove the plugin; run: claude plugin uninstall $PLUGIN_ID"
    fi
  fi
  if grep -qxF '# >>> local-offload claude relaunch >>>' "$HOME/.bashrc" 2>/dev/null; then
    sed -i '/^# >>> local-offload claude relaunch >>>$/,/^# <<< local-offload claude relaunch <<<$/d' "$HOME/.bashrc"
    ok "Removed the claude shell wrapper from $HOME/.bashrc."
  fi
  exit 0
fi

command -v claude >/dev/null || die "claude CLI not found on PATH."
command -v npm >/dev/null || die "npm not found on PATH."
command -v jq >/dev/null || die "jq not found (apt-get install -y jq)."

# Claude Code sessions run in a pasta network namespace (reasoning/pasta-netns.sh) when
# pasta works there; without it they fall back to the host namespace and ss -tn shows the
# host's connections (session-start.sh warns).
if command -v pasta >/dev/null 2>&1; then
  if "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/pasta-netns.sh" --check; then
    ok "pasta works: Claude Code sessions run in a separate network namespace."
  else
    warn "pasta is installed but cannot create a user namespace; run reasoning/setup-pasta.sh as root (Ubuntu 24.04+ AppArmor profile). Sessions will not be network-isolated until then."
  fi
else
  warn "pasta (passt package) is not installed; run reasoning/setup-pasta.sh as root. Sessions fall back to the host network namespace (ss -tn shows the host's connections)."
fi

# Never let any package pull a browser onto this small host.
export PUPPETEER_SKIP_DOWNLOAD=1 PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=1 PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1

# ------------------------------------------------------------------ install
proxy_apply  # npm install -g goes through the proxy when one is set (reasoning/proxy.sh)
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
  changed=1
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

# ------------------------------------------------------------------ register hooks
current="$(read_settings)"
desired="$(jq --arg bash "$(hook_cmd guard-bash.sh)" --arg chrome "$(hook_cmd guard-chrome.sh)" \
  --arg start "$(hook_cmd session-start.sh)" --arg private "$(hook_cmd guard-private.sh)" \
  --arg wtcreate "$(hook_cmd worktree-create.sh)" --arg wtremove "$(hook_cmd worktree-remove.sh)" "$STRIP_OURS"'
  | .hooks.PreToolUse += [
      {matcher: "Bash", hooks: [{type: "command", command: $bash, timeout: 10}]},
      {matcher: "^mcp__chrome-devtools__.*$", hooks: [{type: "command", command: $chrome, timeout: 60}]},
      {matcher: "Bash|Read|Grep|Edit|Write", hooks: [{type: "command", command: $private, timeout: 10}]}
    ]
  | .hooks.SessionStart += [{hooks: [{type: "command", command: $start, timeout: 5}]}]
  | .hooks.WorktreeCreate += [{hooks: [{type: "command", command: $wtcreate, timeout: 60}]}]
  | .hooks.WorktreeRemove += [{hooks: [{type: "command", command: $wtremove, timeout: 60}]}]
  ' <<<"$current")"

if write_settings "$current" "$desired"; then
  changed=1
  ok "Registered the local-offload hooks in $SETTINGS (guard-bash, guard-chrome, guard-private, session-start, worktree-create, worktree-remove)."
else
  ok "local-offload hooks already registered in $SETTINGS."
fi
for script in guard-bash.sh guard-chrome.sh session-start.sh; do
  [[ -x "$HOOKS_DIR/$script" ]] || warn "$HOOKS_DIR/$script is missing: update the installed skill (~/.claude/skills/local-offload/reasoning/self-update.sh)."
done

# ------------------------------------------------------------------ worktree plugin
case "$(plugin_state)" in
  true) ok "The plugin $PLUGIN_ID is already installed." ;;
  false) info "The plugin $PLUGIN_ID is disabled; left as it is." ;;
  *)
    if [[ ! -d "$PLUGIN_DIR" ]]; then
      warn "$PLUGIN_DIR is missing: update the installed skill (~/.claude/skills/local-offload/reasoning/self-update.sh)."
    elif out="$(claude plugin marketplace add "$PLUGIN_DIR" 2>&1 </dev/null && claude plugin install "$PLUGIN_ID" --scope user 2>&1 </dev/null)"; then
      changed=1
      ok "Installed the plugin $PLUGIN_ID (loaded in place from the installed skill)."
    else
      warn "could not install the plugin $PLUGIN_ID (the worktree hooks still work; ExitWorktree then asks for discard_changes): ${out##*$'\n'}"
    fi ;;
esac

# ------------------------------------------------------------------ shell wrapper
BASHRC="$HOME/.bashrc"
WRAPPER_BEGIN='# >>> local-offload claude relaunch >>>'
# shellcheck disable=SC2016  # expanded when ~/.bashrc runs
WRAPPER_LINE='[ -f "$HOME/.claude/skills/local-offload/reasoning/shell/claude-relaunch.bash" ] && . "$HOME/.claude/skills/local-offload/reasoning/shell/claude-relaunch.bash"'
if ((WRAPPER)); then
  if grep -qxF "$WRAPPER_BEGIN" "$BASHRC" 2>/dev/null; then
    ok "The claude shell wrapper is already sourced from $BASHRC."
  else
    printf '\n%s\n%s\n%s\n' "$WRAPPER_BEGIN" "$WRAPPER_LINE" '# <<< local-offload claude relaunch <<<' >>"$BASHRC"
    ok "Added the claude shell wrapper to $BASHRC (Claude Code started from a new shell can restart itself)."
  fi
fi

if ((changed)); then
  echo "Restart Claude Code to load '$NAME' and the hooks."
  echo "CLAUDE_RESTART=needed"
else
  echo "CLAUDE_RESTART=not-needed"
fi
