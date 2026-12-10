#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
portable_tools="$repo/linux"
source "$portable_tools/portable-common.sh"
source "$portable_tools/portable-install.sh"

node=$(command -v node)
run=$(mktemp -d -t dsh-portable-update-test.XXXXXXXX)
trap 'rm -rf -- "$run"' EXIT
portable_root="$run/Portable install"
mkdir -p -- "$portable_root"/{portable-tools,runtime/node/bin,node_modules/.bin}
ln -s -- "$node" "$portable_root/runtime/node/bin/node"
printf 'DSH portable Linux tooling layout 1\n' > "$portable_root/portable-tools/.dsh-portable-linux-managed"

core_fixture() {
  local root=$1 version=$2
  mkdir -p -- "$root/node_modules/.bin"
  printf '%s\n' "$version" > "$root/package.json"
  printf 'lock %s\n' "$version" > "$root/package-lock.json"
  printf 'modules %s\n' "$version" > "$root/node_modules/version"
  touch -- "$root/node_modules/.bin/dsh" "$root/node_modules/.bin/pnpm"
  chmod +x -- "$root/node_modules/.bin/dsh" "$root/node_modules/.bin/pnpm"
}

# Stub network installation so the test isolates the filesystem transaction.
portable_install_core() { core_fixture "$1" "$3"; }

core_fixture "$portable_root" 1.0.0
portable_update 2.0.0
[[ $(<"$portable_root/package.json") == 2.0.0 ]]
[[ $(<"$portable_root/package-lock.json") == 'lock 2.0.0' ]]
[[ $(<"$portable_root/node_modules/version") == 'modules 2.0.0' ]]
backups=("$portable_root/backup/"core-previous.*)
[[ ${#backups[@]} == 1 && $(<"${backups[0]}/package.json") == 1.0.0 ]]

mv() {
  if [[ $3 == "$portable_root/.dsh-linux-update."*/node_modules && $4 == "$portable_root/node_modules" ]]; then
    return 51
  fi
  command mv "$@"
}
set +e
(set -e; portable_update 3.0.0)
result=$?
set -e
[[ $result == 51 ]]
[[ $(<"$portable_root/package.json") == 2.0.0 ]]
[[ $(<"$portable_root/package-lock.json") == 'lock 2.0.0' ]]
[[ $(<"$portable_root/node_modules/version") == 'modules 2.0.0' ]]
printf '%s\n' 'Linux update publication and rollback passed.'
