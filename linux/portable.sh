#!/usr/bin/env bash
set -euo pipefail

portable_tools=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
portable_root=$(cd -P -- "$portable_tools/../.." && pwd)
source "$portable_tools/portable-common.sh"

portable_usage() {
  cat <<'USAGE'
DSH Portable Tools for Linux and WSL2 Ubuntu

  portable.sh menu
  portable.sh deploy <destination> --version <DSH version> [--node <Node version>]
  portable.sh deploy <destination> --manifest <deployment JSON>
    Either deployment mode accepts --node-dir <directory> and --credentials <private.zip>.
  portable.sh restore <archive.tar.gz> <destination> [--extensions <deployment JSON>] [--credentials <private.zip>]
  portable.sh start [DSH Web options]
  portable.sh dsh [DSH CLI arguments]
  portable.sh doctor
  portable.sh update <DSH version> [--node <Node version>]
  portable.sh manifest > deployment.json
  portable.sh package [--with-plugins] <archive.tar.gz>
  portable.sh credentials <private.zip>
  portable.sh extensions <deployment JSON>

Run start, dsh, doctor, update, manifest and package from the installed copy of portable.sh.
USAGE
}

command=${1:-help}
if (( $# )); then
  shift
elif [[ -t 0 && -t 1 ]]; then
  command=menu
fi
case $command in
  menu)
    [[ $# == 0 ]] || portable_fail 'The menu takes no arguments.'
    source "$portable_tools/portable-menu.sh"
    portable_menu
    ;;
  deploy|update)
    source "$portable_tools/portable-install.sh"
    if [[ $command == deploy ]]; then portable_deploy "$@"; else portable_update "$@"; fi
    ;;
  restore)
    portable_require python3
    exec python3 "$portable_tools/portable-archive.py" restore "$@"
    ;;
  extensions)
    [[ $# == 1 && $1 != --* ]] || portable_fail 'Usage: portable.sh extensions <deployment JSON>'
    portable_require_install
    portable_lock_install --exclusive
    exec "$portable_root/runtime/node/bin/node" "$portable_root/portable-tools/portable-extensions.cjs" install "$portable_root" "$1"
    ;;
  start|dsh|doctor|manifest|package|credentials)
    portable_require_install
    portable_lock_install --shared
    portable_launch_env
    dsh_cli="$portable_root/node_modules/.bin/dsh"
    case $command in
      start)
        portable_require python3
        # The Web child inherits this lock. If kernel I/O delays its exit,
        # a new launcher must wait for that process to release the lock.
        exec 8>>"$portable_root/config/.portable-web.lock"
        flock --exclusive -n 8 || portable_fail 'DSH Web is already running or stopping in this installation. Wait for the existing instance to exit.'
        web_arguments=("$@")
        if [[ $(uname -r) == *[Mm]icrosoft* ]]; then
          explicit_port=false
          for option in "$@"; do
            case $option in --port|--port=*) explicit_port=true; break ;; esac
          done
          if [[ $explicit_port == false ]]; then web_arguments=(--port 0 "$@"); fi
        fi
        mkdir -p -- "$portable_root/workspace"
        cd -- "$portable_root/workspace"
        exec python3 "$portable_tools/portable-web.py" /bin/bash -c '
          "$1" "$2" check-web-startup "$3" && exec "${@:4}"
        ' portable-web "$portable_root/runtime/node/bin/node" "$portable_tools/portable-manifest.cjs" \
          "$portable_root" "$dsh_cli" web --no-open "${web_arguments[@]}"
        ;;
      dsh) exec "$dsh_cli" "$@" ;;
      manifest)
        [[ $# == 0 ]] || portable_fail 'Write the deployment manifest using standard output redirection.'
        exec "$portable_root/runtime/node/bin/node" "$portable_root/portable-tools/export-portable-manifest.cjs" "$portable_root"
        ;;
      package)
        portable_require python3
        if [[ $# == 2 && $1 == --with-plugins ]]; then
          exec python3 "$portable_tools/portable-archive.py" package --with-plugins "$portable_root" "$2"
        fi
        [[ $# == 1 && $1 != --* ]] || portable_fail 'Usage: portable.sh package [--with-plugins] <archive.tar.gz>'
        exec python3 "$portable_tools/portable-archive.py" package "$portable_root" "$1"
        ;;
      credentials)
        [[ $# == 1 && $1 != --* ]] || portable_fail 'Usage: portable.sh credentials <private.zip>'
        portable_require python3
        exec python3 "$portable_tools/portable-archive.py" credentials "$portable_root" "$1"
        ;;
      doctor)
        [[ $# == 0 ]] || portable_fail 'Usage: portable.sh doctor'
        portable_require python3
        python3 "$portable_tools/portable-web.py" --check-storage
        architecture=$(portable_linux_arch)
        environment=Linux
        if [[ $(uname -r) == *[Mm]icrosoft* ]]; then environment='Linux (WSL)'; fi
        node="$portable_root/runtime/node/bin/node"
        [[ $("$node" -p 'process.platform + "/" + process.arch') == "linux/$architecture" ]] ||
          portable_fail 'The installed Node runtime does not match this platform.'
        "$node" "$portable_tools/portable-manifest.cjs" verify-native "$portable_root"
        node_version=$("$node" --version)
        pnpm_version=$("$portable_root/node_modules/.bin/pnpm" --version)
        dsh_version=$("$dsh_cli" --version)
        printf 'Environment: %s (%s)\nInstallation: %s\nNode: %s\npnpm: %s\nDSH: %s\n' \
          "$environment" "$architecture" "$portable_root" "$node_version" "$pnpm_version" "$dsh_version"
        "$node" "$portable_tools/portable-manifest.cjs" doctor-profile "$portable_root"
        "$node" "$portable_root/portable-tools/portable-extensions.cjs" doctor "$portable_root"
        ;;
    esac
    ;;
  -h|--help|help) portable_usage ;;
  *) portable_fail "Unknown command: $command. Run portable.sh help." ;;
esac
