# shellcheck shell=bash
# Shared bats helpers for the reasoning-side scripts. Load with: load helpers

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
export REASONING_DIR="$REPO_ROOT/reasoning"

# Temp reasoning.env, a fake ssh first on PATH, no ssh multiplexing.
setup_fake_env() {
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME" "$BATS_TEST_TMPDIR/bin"
  export LOCAL_OFFLOAD_ENV="$BATS_TEST_TMPDIR/reasoning.env"
  cat >"$LOCAL_OFFLOAD_ENV" <<'ENV'
WORK_ALIAS=fake
WORK_USER=u
WORK_PWSH='C:\pwsh\pwsh.exe'
WORK_RUN_TASK='C:\skill\working\run-task.ps1'
ENV
  export WORK_SSH_MUX=0
  unset LOCAL_OFFLOAD_PROJECT LOCAL_OFFLOAD_PROJECT_DIR
  export FAKE_SSH_LOG="$BATS_TEST_TMPDIR/ssh.log"
  export FAKE_SSH_EXIT_FILE="$BATS_TEST_TMPDIR/ssh.exit"
  : >"$FAKE_SSH_LOG"
  rm -f "$FAKE_SSH_EXIT_FILE"
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
# Fake ssh: ignores -O check and -o options, records the last argument (the remote
# command line), exits with the code from FAKE_SSH_EXIT_FILE (default 0).
[[ "${1:-}" == -O ]] && exit 0
printf '%s\n' "${!#}" >>"$FAKE_SSH_LOG"
exit "$(cat "$FAKE_SSH_EXIT_FILE" 2>/dev/null || echo 0)"
SSH
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# Exit code the fake ssh returns.
fake_ssh_exit() { printf '%s' "$1" >"$FAKE_SSH_EXIT_FILE"; }

# The remote command line the fake ssh received last (its last argument).
last_ssh_cmdline() { tail -n 1 "$FAKE_SSH_LOG"; }

# Number of times the fake ssh ran a remote command.
ssh_call_count() { wc -l <"$FAKE_SSH_LOG" | tr -d ' '; }
