#!/usr/bin/env bash

# Loaded by portable.sh. Run operations as child invocations so failures and
# an interrupted Web server return to the menu.
portable_menu_prompt() {
  local prompt=$1 default=${2-}
  printf '%s' "$prompt"
  if [[ -n $default ]]; then printf ' [%s]' "$default"; fi
  printf ': '
  IFS= read -r menu_answer || return 1
  menu_answer=${menu_answer:-$default}
  if [[ $menu_answer == '~/'* ]]; then menu_answer="$HOME/${menu_answer:2}"; fi
}

portable_menu_run() {
  local result=0
  # In particular, keep the parent menu alive when Ctrl+C is sent to the
  # foreground group. The launcher also handles the same interrupt itself.
  trap ':' INT
  bash "$portable_tools/portable.sh" "$@" || result=$?
  trap - INT
  if (( result != 0 && result != 130 )); then
    printf '\nOperation exited with code %d.\n' "$result" >&2
  fi
  return "$result"
}

portable_menu_deploy() {
  local source destination args=()
  printf '\n  1. Restore a Linux Portable archive\n  2. Deploy a specific DSH version\n  3. Deploy from a configuration manifest\n  0. Return\n'
  portable_menu_prompt 'Choose deployment method' 3 || return 0
  case $menu_answer in
    1)
      portable_menu_prompt 'Path to the Linux archive (.tar.gz)' || return 0
      [[ -n $menu_answer ]] || return 0
      source=$menu_answer
      portable_menu_prompt 'Destination directory' "$HOME/DeepSeekHarness" || return 0
      portable_menu_run restore "$source" "$menu_answer" || true
      return 0
      ;;
    2)
      portable_menu_prompt 'Exact DSH version' || return 0
      [[ -n $menu_answer ]] || return 0
      args=(--version "$menu_answer")
      portable_menu_prompt 'Exact Node.js version (Enter to use the release default)' || return 0
      if [[ -n $menu_answer ]]; then args+=(--node "$menu_answer"); fi
      ;;
    3)
      portable_menu_prompt 'Path to the deployment manifest (.json)' || return 0
      [[ -n $menu_answer ]] || return 0
      args=(--manifest "$menu_answer")
      ;;
    0) return 0 ;;
    *) printf '%s\n' 'Choose an option from the menu.' >&2; return 0 ;;
  esac
  portable_menu_prompt 'Destination directory' "$HOME/DeepSeekHarness" || return 0
  destination=$menu_answer
  portable_menu_prompt 'Existing Linux Node.js directory (Enter to download Node.js)' || return 0
  if [[ -n $menu_answer ]]; then args+=(--node-dir "$menu_answer"); fi
  portable_menu_run deploy "$destination" "${args[@]}" || true
}

portable_menu_package() {
  local args=() default
  printf '\n  1. Clean offline archive\n  2. Offline archive with Profile dependencies\n  3. Deployment manifest\n  0. Return\n'
  portable_menu_prompt 'Choose what to export' 1 || return 0
  case $menu_answer in
    1) default="$portable_root/dist/DSH-clean.tar.gz" ;;
    2) default="$portable_root/dist/DSH-plugins.tar.gz"; args=(--with-plugins) ;;
    3)
      portable_menu_prompt 'Manifest output path' "$portable_root/dist/deployment.json" || return 0
      local output=$menu_answer manifest
      if [[ -e $output || -L $output ]]; then
        printf 'Output already exists: %s\n' "$output" >&2
        return 0
      fi
      if manifest=$(bash "$portable_tools/portable.sh" manifest); then
        if mkdir -p -- "$(dirname -- "$output")" && (set -C; printf '%s\n' "$manifest" > "$output"); then
          printf 'Created deployment manifest: %s\n' "$output"
        else
          printf 'Could not write the manifest to %s\n' "$output" >&2
        fi
      fi
      return 0
      ;;
    0) return 0 ;;
    *) printf '%s\n' 'Choose an option from the menu.' >&2; return 0 ;;
  esac
  portable_menu_prompt 'Archive output path' "$default" || return 0
  portable_menu_run package "${args[@]}" "$menu_answer" || true
}

portable_menu() {
  local menu_answer default choice version args=()
  while true; do
    printf '\nDeepSeek Harness Portable\n'
    if portable_is_installed; then
      default=1
      printf '  1. Start DSH Web\n  2. Update DSH\n  3. Package DSH Portable or export a manifest\n'
    else
      default=4
    fi
    printf '  4. Deploy from an archive, a DSH version, or a manifest\n'
    if [[ $default == 1 ]]; then printf '  5. Check startup requirements and Profile dependencies\n'; fi
    printf '  0. Exit\n'
    portable_menu_prompt 'Choose an option' "$default" || return 0
    choice=$menu_answer
    case $choice in
      0) return 0 ;;
      4) portable_menu_deploy; continue ;;
    esac
    if [[ $default != 1 ]]; then
      printf '%s\n' 'Deploy DSH before using its installed options.' >&2
      continue
    fi
    case $choice in
      1)
        portable_menu_prompt 'Web port (0 picks a free port)' 0 || return 0
        portable_menu_run start --port "$menu_answer" || true
        ;;
      2)
        portable_menu_prompt 'Exact DSH version' || return 0
        version=$menu_answer
        if [[ -n $version ]]; then
          args=()
          portable_menu_prompt 'Exact Node.js version (Enter to keep the current version)' || return 0
          if [[ -n $menu_answer ]]; then args=(--node "$menu_answer"); fi
          portable_menu_run update "$version" "${args[@]}" || true
        fi
        ;;
      3) portable_menu_package ;;
      5) portable_menu_run doctor || true ;;
      *) printf '%s\n' 'Choose an option from the menu.' >&2 ;;
    esac
  done
}
