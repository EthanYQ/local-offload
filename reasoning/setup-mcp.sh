#!/usr/bin/env bash
echo "setup-mcp.sh is deprecated: it now runs setup-claude.sh (MCP server and hooks)." >&2
exec "$(dirname "$0")/setup-claude.sh" "$@"
