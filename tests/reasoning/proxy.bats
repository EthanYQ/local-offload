#!/usr/bin/env bats
# The reasoning side's network proxy: reasoning/proxy.sh and the common.sh helpers.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  export LOCAL_OFFLOAD_PROXY_FILE="$BATS_TEST_TMPDIR/cfg/proxy.url"
  PROXY="$REASONING_DIR/proxy.sh"
  SECRET="http://10.9.8.7:3128"
  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY
}

lib() { bash -c "source '$REASONING_DIR/common.sh'; $1"; }

@test "the default is direct" {
  run "$PROXY" status
  [ "$status" -eq 0 ]
  [ "$output" = PROXY=direct ]
}

@test "set stores the URL with mode 600 and never prints it" {
  run "$PROXY" set "$SECRET"
  [ "$status" -eq 0 ]
  [[ "$output" != *10.9.8.7* && "$output" != *3128* ]]
  [[ "$output" == *PROXY=set ]]
  [ "$(cat "$LOCAL_OFFLOAD_PROXY_FILE")" = "$SECRET" ]
  [ "$(stat -c %a "$LOCAL_OFFLOAD_PROXY_FILE")" = 600 ]
  run "$PROXY" status
  [ "$output" = PROXY=set ]
}

@test "set rejects invalid URLs without storing or echoing them" {
  for bad in "ftp://h:1" "http://h" "http://u:p@h:8080" "http://[::1]:8080" "http://h:70000" "socks4://h:1080" "h:8080"; do
    run "$PROXY" set "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" != *"$bad"* ]]
  done
  [ ! -e "$LOCAL_OFFLOAD_PROXY_FILE" ]
}

@test "set accepts http, socks5 and socks5h" {
  for good in "http://127.0.0.1:8080" "socks5://proxy.lan:1080/" "socks5h://127.0.0.1:1"; do
    run "$PROXY" set "$good"
    [ "$status" -eq 0 ]
  done
}

@test "set without a URL and without a terminal refuses" {
  run "$PROXY" set </dev/null
  [ "$status" -eq 1 ]
  [ ! -e "$LOCAL_OFFLOAD_PROXY_FILE" ]
}

@test "clear returns to direct" {
  "$PROXY" set "$SECRET" >/dev/null
  run "$PROXY" clear
  [ "$status" -eq 0 ]
  [[ "$output" == *PROXY=direct ]]
  [ ! -e "$LOCAL_OFFLOAD_PROXY_FILE" ]
}

@test "an invalid file is reported as invalid, without its contents" {
  mkdir -p "$(dirname "$LOCAL_OFFLOAD_PROXY_FILE")"
  echo "garbage-secret" >"$LOCAL_OFFLOAD_PROXY_FILE"
  run "$PROXY" status
  [ "$output" = PROXY=invalid ]
}

@test "proxy_apply exports nothing for direct" {
  run lib 'proxy_apply; echo "[${https_proxy:-}][${HTTPS_PROXY:-}][${ALL_PROXY:-}]"'
  [ "$status" -eq 0 ]
  [ "$output" = "[][][]" ]
}

@test "proxy_apply exports the proxy variables and keeps localhost direct" {
  "$PROXY" set "$SECRET" >/dev/null
  run lib 'proxy_apply; echo "$http_proxy|$https_proxy|$HTTPS_PROXY|$ALL_PROXY|$NO_PROXY"'
  [ "$status" -eq 0 ]
  [ "$output" = "$SECRET|$SECRET|$SECRET|$SECRET|localhost,127.0.0.1,::1" ]
}

@test "proxy_apply stops on an invalid file without printing it" {
  mkdir -p "$(dirname "$LOCAL_OFFLOAD_PROXY_FILE")"
  echo "http://garbage-secret" >"$LOCAL_OFFLOAD_PROXY_FILE"
  run lib 'proxy_apply; echo reached'
  [ "$status" -eq 1 ]
  [[ "$output" != *reached* && "$output" != *garbage-secret* ]]
}

@test "probe.sh reports only the proxy state" {
  setup_fake_env
  export LOCAL_OFFLOAD_PROXY_FILE="$BATS_TEST_TMPDIR/cfg/proxy.url"
  "$PROXY" set "$SECRET" >/dev/null
  run "$REASONING_DIR/probe.sh"
  [[ "$output" == *proxy* ]]
  [[ "$output" != *10.9.8.7* ]]
}

@test "check is direct without a file and invalid for a bad file" {
  run "$PROXY" check
  [ "$output" = PROXY=direct ]
  mkdir -p "$(dirname "$LOCAL_OFFLOAD_PROXY_FILE")"
  echo "not a url" >"$LOCAL_OFFLOAD_PROXY_FILE"
  run "$PROXY" check
  [ "$output" = PROXY=invalid ]
}

@test "check tells a listening proxy port from a closed one, without printing the URL" {
  port_file="$BATS_TEST_TMPDIR/port"
  python3 -c 'import socket,sys,time
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(5)
open(sys.argv[1],"w").write(str(s.getsockname()[1])); time.sleep(20)' "$port_file" 3>&- &
  listener=$!
  for _ in $(seq 50); do [[ -s "$port_file" ]] && break; sleep 0.1; done
  port="$(cat "$port_file")"
  "$PROXY" set "http://127.0.0.1:$port" >/dev/null
  run "$PROXY" check
  kill "$listener"
  [ "$status" -eq 0 ]
  [ "$output" = PROXY=reachable ]
  "$PROXY" set "http://127.0.0.1:$port" >/dev/null
  run "$PROXY" check
  [ "$output" = PROXY=unreachable ]
  [[ "$output" != *"$port"* ]]
}
