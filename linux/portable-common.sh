#!/usr/bin/env bash

portable_fail() {
  printf 'Portable: %s\n' "$*" >&2
  exit 1
}

portable_require() {
  local name
  for name in "$@"; do
    command -v "$name" >/dev/null || portable_fail "Required command is missing: $name"
  done
}

portable_linux_arch() {
  [[ $(uname -s) == Linux ]] || portable_fail 'Run these tools in Linux or an Ubuntu WSL2 shell.'
  getconf GNU_LIBC_VERSION >/dev/null 2>&1 || portable_fail 'The portable Node.js runtime requires glibc.'
  case $(uname -m) in
    x86_64) printf '%s\n' x64 ;;
    aarch64|arm64) printf '%s\n' arm64 ;;
    *) portable_fail "Unsupported Linux architecture: $(uname -m)" ;;
  esac
}

portable_is_installed() {
  [[ -f $portable_root/portable-tools/.dsh-portable-linux-managed &&
     -x $portable_root/runtime/node/bin/node &&
     -x $portable_root/node_modules/.bin/dsh &&
     -x $portable_root/node_modules/.bin/pnpm ]]
}

portable_require_install() {
  portable_is_installed || portable_fail 'Linux Portable installation is missing or incomplete. Run deploy or restore first.'
}

portable_launch_env() {
  export DSH_HOME="$portable_root/data"
  export XDG_CONFIG_HOME="$portable_root/config"
  export NPM_CONFIG_CACHE="$portable_root/cache/npm"
  export DSH_PORTABLE_ROOT="$portable_root"
  export NPM_CONFIG_USERCONFIG="$portable_root/config/npmrc"
  export PNPM_CONFIG_STORE_DIR="$portable_root/cache/pnpm-store"
  export PNPM_HOME="$portable_root/runtime/pnpm-home"
  export PATH="$portable_root/runtime/node/bin:$portable_root/node_modules/.bin:$PATH"
}

portable_lock_install() {
  portable_require flock
  mkdir -p -- "$portable_root/config"
  exec 9>>"$portable_root/config/.portable.lock"
  flock "$1" -n 9 || portable_fail 'The installation is in use. Stop DSH Web and other Portable commands before updating.'
}

portable_exact_version() {
  local core='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
  [[ $1 =~ ^${core}(-[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*)?(\+[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*)?$ ]]
}

portable_node_version() {
  [[ $1 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}
