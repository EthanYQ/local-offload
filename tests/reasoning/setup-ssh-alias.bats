#!/usr/bin/env bats
# setup-ssh-alias.sh: the reasoning.env it writes.

load helpers

setup() {
  setup_fake_env
  export SSH_CONFIG="$BATS_TEST_TMPDIR/ssh_config"
  export WORK_IDENTITY="$BATS_TEST_TMPDIR/id_test"
  ssh-keygen -q -t ed25519 -N '' -f "$WORK_IDENTITY"
  export WORK_SSH_PORT=1  # nothing listens: the script stops after writing its files
}

@test "--reasoning-dev-root is written to reasoning.env and kept on a later run" {
  run "$REASONING_DIR/setup-ssh-alias.sh" --yes --reasoning-dev-root "/srv/dev root"
  [ "$status" -eq 1 ]
  grep -qxF 'REASONING_DEV_ROOT=/srv/dev\ root' "$LOCAL_OFFLOAD_ENV"
  grep -qxF 'WORK_USER=u' "$LOCAL_OFFLOAD_ENV"
  run "$REASONING_DIR/setup-ssh-alias.sh" --yes
  grep -qxF 'REASONING_DEV_ROOT=/srv/dev\ root' "$LOCAL_OFFLOAD_ENV"
}
