#!/usr/bin/env bash
# Prepare pasta (passt) on the reasoning side so Claude Code sessions can run in a separate
# network namespace (reasoning/pasta-netns.sh, used by agent-session.sh and the claude
# wrapper): installs the passt package and, on Ubuntu 24.04+ where unprivileged user
# namespaces are restricted by AppArmor, adds the profile that lets pasta create its user
# namespace. Idempotent.
#
#   sudo reasoning/setup-pasta.sh
#
# Exit: 0 ready; 1 an error or pasta still cannot start.
set -euo pipefail

if [[ $(id -u) -ne 0 ]]; then
  echo "run as root: sudo $0" >&2
  exit 1
fi

if ! command -v pasta >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq passt
fi

# Ubuntu 24.04+: kernel.apparmor_restrict_unprivileged_userns=1 refuses pasta's clone().
if [[ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" == 1 ]]; then
  if ! command -v apparmor_parser >/dev/null 2>&1; then
    echo "apparmor_parser not found; cannot allow pasta the user namespace" >&2
    exit 1
  fi
  profile=/etc/apparmor.d/pasta
  if [[ ! -f $profile ]] || ! grep -q 'userns,' "$profile"; then
    if [[ -f $profile ]]; then
      # Not inside /etc/apparmor.d: every file there is loaded at boot.
      backup="/var/backups/apparmor-pasta.$(date +%Y%m%d-%H%M%S)"
      cp -p "$profile" "$backup"
      echo "the previous $profile is kept as $backup"
    fi
    printf '%s\n' \
      'abi <abi/4.0>,' \
      'include <tunables/global>' \
      '' \
      '/usr/bin/pasta flags=(unconfined) {' \
      '  userns,' \
      '}' >"$profile"
    echo "wrote AppArmor profile $profile (userns for /usr/bin/pasta)"
  fi
  # Every time: an earlier run may have written the profile without loading it.
  apparmor_parser -r "$profile"
fi

# Smoke test as the login user (SUDO_USER when run through sudo).
user=${SUDO_USER:-$(id -un)}
if [[ $user != root ]]; then
  printf -v check '%q --check' "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/pasta-netns.sh"
  if ! su -s /bin/bash "$user" -c "$check"; then
    echo "pasta still cannot start for user $user; to see why: su -s /bin/sh $user -c 'pasta -f -d -- true'" >&2
    exit 1
  fi
fi
echo "pasta is ready."
