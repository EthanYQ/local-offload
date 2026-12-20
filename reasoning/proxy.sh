#!/usr/bin/env bash
# The network proxy of the reasoning side's own internet calls (git fetch, npm, the Claude
# Code installer). Default: direct connections.
#
#   proxy.sh status        prints PROXY=direct, PROXY=set or PROXY=invalid (never the URL)
#   proxy.sh check         prints PROXY=direct, PROXY=reachable, PROXY=unreachable or
#                          PROXY=invalid: whether the proxy's port answers (3 s)
#   proxy.sh set [URL]     stores URL (scheme://host:port; http, socks5 or socks5h). Without
#                          URL it is read from the terminal without echo, so it stays out of
#                          the shell history and the agent's transcript.
#   proxy.sh clear         back to direct connections (removes the file)
#
# The file is $LOCAL_OFFLOAD_PROXY_FILE, default ~/.config/local-offload/proxy.url, mode 600.
# The proxy details are private: the agent asks the user before reading or changing them.
# Exit codes: 0 done, 1 error, 2 usage or an invalid URL.
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

file="$(proxy_file)"
case "${1:-status}" in
  status)
    echo "PROXY=$(proxy_state)"
    ;;
  check)
    echo "PROXY=$(proxy_check)"
    ;;
  set)
    url="${2:-}"
    if [[ -z "$url" ]]; then
      [[ -t 0 ]] || die "No URL given and no terminal to read one from. Run it yourself: reasoning/proxy.sh set"
      IFS= read -rs -p 'Proxy URL (scheme://host:port; http, socks5 or socks5h): ' url
      echo
    fi
    url="${url//[[:space:]]/}"
    if ! proxy_valid "$url"; then
      err "Not a valid proxy URL. Use scheme://host:port with http, socks5 or socks5h, without user name or password."
      exit 2
    fi
    mkdir -p "$(dirname "$file")"
    (umask 077 && printf '%s\n' "$url" >"$file.tmp") && mv -f "$file.tmp" "$file"
    chmod 600 "$file"
    ok "Proxy stored in $file. The reasoning side's internet calls now use it."
    echo "PROXY=set"
    ;;
  clear)
    rm -f "$file"
    ok "Proxy cleared: the reasoning side connects directly."
    echo "PROXY=direct"
    ;;
  -h | --help) usage ;;
  *) usage ;;
esac
