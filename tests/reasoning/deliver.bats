#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  DELIVER="$REASONING_DIR/deliver.sh"
  export FAKE_SCP_LOG="$BATS_TEST_TMPDIR/scp.log"
  : >"$FAKE_SCP_LOG"
  cat >"$BATS_TEST_TMPDIR/bin/scp" <<'SCP'
#!/usr/bin/env bash
# Fake scp: records its arguments and the staged files, exits with FAKE_SCP_EXIT (default 0).
printf '%s\n' "$*" >>"$FAKE_SCP_LOG"
for a in "$@"; do [[ -d "$a" ]] && ls "$a" >>"$FAKE_SCP_LOG"; done
exit "${FAKE_SCP_EXIT:-0}"
SCP
  chmod +x "$BATS_TEST_TMPDIR/bin/scp"
  cd "$BATS_TEST_TMPDIR"
  printf 'x' >"a 图.svg"
}

decoded_script() {
  local b64
  b64="$(sed -E 's/.*-CommandBase64 ([^ ]+).*/\1/' <<<"$(last_ssh_cmdline)")"
  printf '%s' "$b64" | base64 -d
}

@test "no arguments prints usage and exits 2" {
  run "$DELIVER"
  [ "$status" -eq 2 ]
}

@test "a missing file exits 2 before any copy" {
  run "$DELIVER" missing.png
  [ "$status" -eq 2 ]
  [ ! -s "$FAKE_SCP_LOG" ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "--dir prints the default folder when WORK_DELIVER_DIR is unset" {
  run "$DELIVER" --dir
  [ "$status" -eq 0 ]
  [ "$output" = 'DELIVER_DIR=%USERPROFILE%\Downloads' ]
}

@test "--dir prints WORK_DELIVER_DIR from reasoning.env" {
  echo 'WORK_DELIVER_DIR=D:\\Out' >>"$LOCAL_OFFLOAD_ENV"
  run "$DELIVER" --dir
  [ "$output" = 'DELIVER_DIR=D:\Out' ]
}

@test "stages the files with one scp, then moves them with -NoFlush, folder as base64" {
  echo 'WORK_DELIVER_DIR=D:\\Out' >>"$LOCAL_OFFLOAD_ENV"
  run "$DELIVER" "a 图.svg"
  [ "$status" -eq 0 ]
  grep -q -- '-r .*lo-deliver-.* fake:AppData/Local/Temp/' "$FAKE_SCP_LOG"
  grep -qx 'a 图.svg' "$FAKE_SCP_LOG"
  [ "$(ssh_call_count)" -eq 1 ]
  [[ "$(last_ssh_cmdline)" == *" -NoFlush"* ]]
  local script
  script="$(decoded_script)"
  [[ "$script" == *"FromBase64String('$(printf '%s' 'D:\Out' | base64 -w0)')"* ]]
  [[ "$script" == *'AppData\Local\Temp\lo-deliver-'* ]]
  [[ "$script" == *'Test-Path -LiteralPath $target'* ]]
}

@test "a failed scp exits with its code and runs nothing on the working side" {
  FAKE_SCP_EXIT=1 run "$DELIVER" "a 图.svg"
  [ "$status" -eq 1 ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "a failed move exits with its code" {
  fake_ssh_exit 1
  run "$DELIVER" "a 图.svg"
  [ "$status" -eq 1 ]
  [[ "$output" == *"delivery folder failed"* ]]
}
