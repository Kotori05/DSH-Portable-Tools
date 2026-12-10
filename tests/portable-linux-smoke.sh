#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
dsh_version=${1:-0.2.2-rc.5}
node_version=${2:-24.22.1}
run=$(mktemp -d -t dsh-portable-smoke.XXXXXXXX)
server_pid=
cleanup() {
  local status=$?
  if [[ -n $server_pid ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if (( status != 0 )) && [[ ${DSH_PORTABLE_SMOKE_KEEP_ON_FAILURE:-0} == 1 ]]; then
    printf 'Failed test files kept at %s\n' "$run" >&2
  else
    rm -rf -- "$run"
  fi
  return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

python3 "$repo/launcher/build-release-tar.py" --output-path "$run/tools.tar.gz"
tar -xzf "$run/tools.tar.gz" -C "$run"
bootstrap="$run/DeepSeekHarness/portable-tools/linux/portable.sh"
bash "$bootstrap" help

install="$run/Installed Portable"
manifest="$run/deploy.json"
printf '{"schemaVersion":1,"dshVersion":"%s","nodeVersion":"%s","profiles":[{"name":"smoke","dependencies":{"is-number":"7.0.0"},"bundles":[]}]}\n' \
  "$dsh_version" "$node_version" > "$manifest"
node_args=()
if [[ -n ${DSH_PORTABLE_SMOKE_NODE_DIR:-} ]]; then
  node_args=(--node-dir "$DSH_PORTABLE_SMOKE_NODE_DIR")
fi
bash "$bootstrap" deploy "$install" --manifest "$manifest" "${node_args[@]}"
launcher="$install/portable-tools/linux/portable.sh"
bash "$launcher" doctor
[[ $(bash "$launcher" dsh --version) == "$dsh_version" ]]
bash "$launcher" manifest > "$run/exported.json"
python3 - "$manifest" "$run/exported.json" <<'PY'
import json
import sys
from pathlib import Path

assert json.loads(Path(sys.argv[1]).read_text()) == json.loads(Path(sys.argv[2]).read_text())
PY

bash "$launcher" start --port 0 > "$run/server.log" 2>&1 &
server_pid=$!
url=
for (( i = 0; i < 80; i++ )); do
  url=$(sed -n 's/^dsh web: \(http:\/\/127\.0\.0\.1:[0-9][0-9]*[^ ]*\)$/\1/p' "$run/server.log")
  if [[ -n $url ]]; then break; fi
  if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
  sleep 0.5
done
if [[ -z $url ]]; then
  sed -E '/^dsh web: https?:/d' "$run/server.log" >&2
  printf '%s\n' 'DSH Web did not advertise a loopback URL.' >&2
  exit 1
fi
# The launch token is exchanged for a session cookie via a 303 redirect.
curl -q --noproxy '*' --location --cookie '' --fail --silent --show-error --max-time 10 "$url" -o "$run/web.html"
if ! grep -Fq '__DSH_BOOT__' "$run/web.html"; then
  printf '%s\n' 'DSH Web returned HTML without its boot manifest.' >&2
  exit 1
fi
if bash "$launcher" update "$dsh_version" > "$run/locked-update.log" 2>&1; then
  printf '%s\n' 'An update unexpectedly proceeded while DSH Web held the install lock.' >&2
  exit 1
fi
grep -Fq 'The installation is in use' "$run/locked-update.log"
printf '%s\n' 'DSH Web served the application on a free loopback port.'
kill "$server_pid"
wait "$server_pid" || true
server_pid=

bash "$launcher" package "$run/clean.tar.gz"
bash "$launcher" package --with-plugins "$run/plugins.tar.gz"
for variant in clean plugins; do
  restored="$run/Restored $variant"
  bash "$bootstrap" restore "$run/$variant.tar.gz" "$restored"
  bash "$restored/portable-tools/linux/portable.sh" doctor
  [[ $(bash "$restored/portable-tools/linux/portable.sh" dsh --version) == "$dsh_version" ]]
  profile="$restored/data/profiles/smoke/node_modules/is-number/package.json"
  if [[ $variant == plugins ]]; then
    [[ -f $profile ]]
  else
    [[ ! -e $profile ]]
  fi
done
printf '%s\n' 'Linux Portable release, deploy, launch, manifest and archive checks passed.'
