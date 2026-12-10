#!/usr/bin/env bats
# clear-stale-listeners.sh: ends only stale sshd sessions of the caller that hold a port.
# The script is sourced; ss, /proc and kill are replaced by fixtures:
#   LISTEN_FIXTURE  `ss -Hltnp` lines        ESTAB_FIXTURE  `ss -Htnp` lines
#   PROCS           "<pid> <comm> <uid> <ppid>" lines
#   KILLED          the pids signal_pid was called with

bats_require_minimum_version 1.5.0

load helpers

setup() {
  # shellcheck source=/dev/null
  source "$REASONING_DIR/clear-stale-listeners.sh"
  LISTEN_FIXTURE="$BATS_TEST_TMPDIR/listen"
  ESTAB_FIXTURE="$BATS_TEST_TMPDIR/estab"
  PROCS="$BATS_TEST_TMPDIR/procs"
  KILLED="$BATS_TEST_TMPDIR/killed"
  : >"$LISTEN_FIXTURE" ; : >"$ESTAB_FIXTURE" ; : >"$KILLED"
  # The caller: this shell ($$) runs in sshd session 500, child of the listener 100.
  printf '%s\n' "$$ bash 1000 500" "500 sshd 1000 100" "100 sshd 0 1" >"$PROCS"
  export SSH_CLIENT='203.0.113.7 50000 22'
  ss() {
    case "$1" in
      -Hltnp) cat "$LISTEN_FIXTURE" ;;
      -Htnp) cat "$ESTAB_FIXTURE" ;;
      *) return 1 ;;
    esac
  }
  proc_comm() { awk -v p="$1" '$1 == p { print $2 }' "$PROCS"; }
  proc_uid() { awk -v p="$1" '$1 == p { print $3 }' "$PROCS"; }
  proc_ppid() { awk -v p="$1" '$1 == p { print $4 }' "$PROCS"; }
  caller_uid() { echo 1000; }
  # Ending a process drops its listeners (unless it is in SURVIVORS).
  SURVIVORS=''
  signal_pid() {
    echo "$1 $2" >>"$KILLED"
    [[ " $SURVIVORS " == *" $2 "* ]] && return 0
    local rest
    rest="$(grep -v "pid=$2," "$LISTEN_FIXTURE" || true)"
    printf '%s\n' "$rest" | sed '/^$/d' >"$LISTEN_FIXTURE"
  }
  WAIT_STEPS=2 WAIT_INTERVAL=0
}

# A listener on 127.0.0.1:<port> owned by <pid>.
listener() { echo "LISTEN 0 128 127.0.0.1:$1 0.0.0.0:* users:((\"sshd\",pid=$2,fd=5))" >>"$LISTEN_FIXTURE"; }
# The SSH connection of session <pid> from <peer ip> (to server port 22).
session() { echo "ESTAB 0 0 198.51.100.1:22 $2:40000 users:((\"sshd\",pid=$1,fd=4))" >>"$ESTAB_FIXTURE"; }
proc() { echo "$*" >>"$PROCS"; }

@test "a free port is reported FREE and nothing is killed" {
  run --separate-stderr main 9876
  [ "$status" -eq 0 ]
  [[ "$output" == *"CALLER=203.0.113.7"* ]]
  [[ "$output" == *"FREE=9876"* ]]
  [ ! -s "$KILLED" ]
}

@test "a stale sshd session of the caller's IP that holds the port is ended" {
  proc 700 sshd 1000 100
  listener 9876 700
  session 700 203.0.113.7
  run --separate-stderr main 9876
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLEARED=9876 pid 700"* ]]
  [[ "$output" != *"BUSY="* ]]
  grep -qx 'TERM 700' "$KILLED"
}

@test "an IPv4-mapped peer address counts as the caller's IP" {
  proc 700 sshd 1000 100
  listener 9876 700
  session 700 '[::ffff:203.0.113.7]'
  run --separate-stderr main 9876
  [[ "$output" == *"CLEARED=9876 pid 700"* ]]
}

@test "a session from another IP is kept and the port reported BUSY" {
  proc 700 sshd 1000 100
  listener 9876 700
  session 700 192.0.2.9
  run --separate-stderr main 9876
  [ "$status" -eq 1 ]
  [[ "$output" == *"KEPT=9876 pid 700: SSH peer 192.0.2.9 is not the caller 203.0.113.7"* ]]
  [[ "$output" == *"BUSY=9876"* ]]
  [ ! -s "$KILLED" ]
}

@test "a listener that is not sshd is kept" {
  proc 701 python3 1000 1
  listener 9876 701
  run --separate-stderr main 9876
  [ "$status" -eq 1 ]
  [[ "$output" == *"KEPT=9876 pid 701: not an sshd session (python3)"* ]]
  [ ! -s "$KILLED" ]
}

@test "an sshd session of another user is kept" {
  proc 702 sshd 0 100
  listener 9876 702
  session 702 203.0.113.7
  run --separate-stderr main 9876
  [[ "$output" == *"KEPT=9876 pid 702: owned by uid 0, not the caller (uid 1000)"* ]]
  [ ! -s "$KILLED" ]
}

@test "the caller's own session is never ended" {
  listener 9876 500
  session 500 203.0.113.7
  run --separate-stderr main 9876
  [[ "$output" == *"KEPT=9876 pid 500: the caller's own session"* ]]
  [ ! -s "$KILLED" ]
}

@test "the sshd listener (parent 1) is never ended" {
  proc 703 sshd 1000 1
  listener 9876 703
  session 703 203.0.113.7
  run --separate-stderr main 9876
  [[ "$output" == *"KEPT=9876 pid 703: the sshd listener"* ]]
  [ ! -s "$KILLED" ]
}

@test "a listener on another address or port is not touched" {
  proc 704 sshd 1000 100
  session 704 203.0.113.7
  echo 'LISTEN 0 128 0.0.0.0:9876 0.0.0.0:* users:(("sshd",pid=704,fd=5))' >>"$LISTEN_FIXTURE"
  echo 'LISTEN 0 128 127.0.0.1:19876 0.0.0.0:* users:(("sshd",pid=704,fd=6))' >>"$LISTEN_FIXTURE"
  run --separate-stderr main 9876
  [ "$status" -eq 0 ]
  [[ "$output" == *"FREE=9876"* ]]
  [ ! -s "$KILLED" ]
}

@test "a session that ignores TERM gets KILL" {
  proc 700 sshd 1000 100
  listener 9876 700
  session 700 203.0.113.7
  SURVIVORS=700
  signal_pid() {
    echo "$1 $2" >>"$KILLED"
    [[ "$1" == KILL ]] && : >"$LISTEN_FIXTURE"
    return 0
  }
  run --separate-stderr main 9876
  [ "$status" -eq 0 ]
  grep -qx 'TERM 700' "$KILLED"
  grep -qx 'KILL 700' "$KILLED"
  [[ "$output" == *"CLEARED=9876 pid 700"* ]]
}

@test "several ports: each gets its own line" {
  proc 700 sshd 1000 100
  listener 2222 700
  listener 9222 700
  session 700 203.0.113.7
  run --separate-stderr main 2222 9222 9876
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLEARED=2222 pid 700"* ]]
  [[ "$output" == *"FREE=9876"* ]]
  [ "$(grep -c '^TERM 700$' "$KILLED")" -eq 1 ]
}

@test "without SSH_CLIENT it refuses (exit 2)" {
  unset SSH_CLIENT
  run --separate-stderr main 9876
  [ "$status" -eq 2 ]
  [[ "$output" == *"ERROR="* ]]
}

@test "a port that is not a number in 1024-65535 is a usage error" {
  run --separate-stderr main 22
  [ "$status" -eq 2 ]
  run --separate-stderr main abc
  [ "$status" -eq 2 ]
  run --separate-stderr main
  [ "$status" -eq 2 ]
}

@test "an sshd session without an SSH connection on the caller's sshd port is kept" {
  proc 705 sshd 1000 100
  listener 9876 705
  run --separate-stderr main 9876
  [[ "$output" == *"KEPT=9876 pid 705: no SSH connection on port 22"* ]]
  [ ! -s "$KILLED" ]
}

@test "without a working ss it reports ERROR (exit 2) instead of FREE" {
  ss() { return 127; }
  run --separate-stderr main 9876
  [ "$status" -eq 2 ]
  [[ "$output" == *"ERROR=ss"* ]]
  [[ "$output" != *"FREE="* ]]
}
