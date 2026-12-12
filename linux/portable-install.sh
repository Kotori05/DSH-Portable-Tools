#!/usr/bin/env bash

portable_copy_tools() {
  local dest=$1/portable-tools shared
  local scripts=(portable.sh portable-common.sh portable-install.sh portable-manifest.cjs portable-archive.py portable-menu.sh portable-web.py)
  local helpers=(export-portable-manifest.cjs portable-locks.cjs portable-utf8.cjs portable-i18n.cjs portable-extensions.cjs portable-settings-archive.cjs)
  shared="$portable_tools/.."
  [[ -f $shared/export-portable-manifest.cjs ]] || shared="$shared/root"
  mkdir -p -- "$dest/linux"
  (
    cd -- "$portable_tools"
    cp -- "${scripts[@]}" "$dest/linux/"
  )
  (
    cd -- "$shared"
    cp -- "${helpers[@]}" "$dest/"
  )
  chmod 755 -- "$dest/linux/portable.sh"
  printf 'DSH portable Linux tooling layout 1\n' > "$dest/.dsh-portable-linux-managed"
}

portable_install_phase() {
  printf '[Install] %s\n' "$1" | tee -a -- "$install_log"
}

portable_install_fail() {
  printf 'Portable: %s\n' "$1" | tee -a -- "$install_log" >&2
  exit 1
}

portable_finish_install_log() {
  [[ -n $install_log ]] || return 0
  if (( $1 == 0 )); then
    rm -f -- "$install_log"
  else
    printf 'Portable: installation failed (exit %s). Log: %s\n' "$1" "$install_log" >&2
    printf '[Install] Failed (exit %s).\n' "$1" >> "$install_log" || true
  fi
}

portable_download() {
  local status
  # curl can report malformed proxy URLs before a Node runtime is available.
  curl -q --fail --silent --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 15 --max-time 240 --retry 2 --output "$2" "https://nodejs.org/dist/$1" || {
    status=$?
    portable_install_phase "Could not download $1 (curl exit $status)."
    return "$status"
  }
}

portable_install_node() {
  local stage=$1 version=$2 arch=$3 archive sum
  if [[ -z $version ]]; then
    portable_install_phase 'Looking up the latest stable Node.js release.'
    portable_download index.tab "$stage/index.tab"
    version=$(awk -v platform="linux-$arch" -F '\t' \
      'NR > 1 && $4 != "-" && $10 != "-" && index("," $3 ",", "," platform ",") { print substr($1, 2) }' \
      "$stage/index.tab" | sort -Vr | sed -n '1p')
  fi
  portable_node_version "$version" || portable_install_fail 'Could not select a stable Node.js version. Use --node X.Y.Z.'
  archive="node-v$version-linux-$arch.tar.gz"
  portable_install_phase "Downloading Node.js $version (linux-$arch)."
  portable_download "v$version/SHASUMS256.txt" "$stage/SHASUMS256.txt"
  sum=$(awk -v file="$archive" '$2 == file { print $1 }' "$stage/SHASUMS256.txt")
  [[ $sum =~ ^[0-9a-fA-F]{64}$ ]] || portable_install_fail "No SHA-256 checksum published for $archive."
  portable_download "v$version/$archive" "$stage/$archive"
  portable_install_phase "Verifying and extracting Node.js $version."
  (cd -- "$stage" && printf '%s  %s\n' "$sum" "$archive" | sha256sum --check --status) ||
    portable_install_fail "SHA-256 verification failed for $archive."
  mkdir -p -- "$stage/runtime/node"
  tar -xzf "$stage/$archive" --strip-components=1 --no-same-owner -C "$stage/runtime/node"
  portable_check_node "$stage/runtime/node" "$version" "$arch"
}

portable_check_node() {
  local runtime=$1 expected=$2 arch=$3 actual
  [[ -x $runtime/bin/node && -f $runtime/lib/node_modules/npm/bin/npm-cli.js ]] ||
    portable_install_fail 'The Node.js directory must include bin/node and lib/node_modules/npm.'
  actual=$("$runtime/bin/node" -p 'process.version.slice(1)')
  portable_node_version "$actual" || portable_install_fail 'Expected a stable portable Node.js release.'
  [[ -z $expected || $actual == "$expected" ]] || portable_install_fail "Expected Node.js $expected, found $actual."
  [[ $("$runtime/bin/node" -p 'process.platform + "/" + process.arch') == "linux/$arch" ]] ||
    portable_install_fail 'The Node.js runtime does not match this Linux architecture.'
}

portable_prepare_manifest() {
  python3 - "$1" "$2" <<'PY'
import json
import re
import sys
from pathlib import Path

version = re.compile(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*)?(\+[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*)?')
node_version = re.compile(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)')
name_part = r'[a-z0-9_](?:[a-z0-9_.-]*[a-z0-9_-])?'
package_name = re.compile(rf'(?:@{name_part}/)?{name_part}')
reserved = re.compile(r'(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\..*)?')
repository = r'([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_-][A-Za-z0-9_.-]*)'
github = re.compile(rf'github:{repository}#([0-9a-fA-F]{{40}})')
tarball = re.compile(rf'https://codeload\.github\.com/{repository}/tar\.gz/([0-9a-fA-F]{{40}})')


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def fields(value, names):
    return isinstance(value, dict) and set(value) == set(names.split())


def valid_package(name):
    return matches(package_name, name) and not reserved.fullmatch(name.split('/')[-1])


def dependency_source(value):
    if matches(version, value) or matches(tarball, value):
        return value
    if matches(github, value):
        repo, commit = github.fullmatch(value).groups()
        return f'https://codeload.github.com/{repo}/tar.gz/{commit}'
    raise ValueError('Use exact npm versions or public GitHub commits for Profile dependencies.')


def prepare(source, destination):
    if not source.is_file() or source.stat().st_size > 1024 * 1024:
        raise ValueError('Select a deployment manifest no larger than 1 MiB.')
    manifest = json.loads(source.read_text(encoding='utf-8-sig'))
    schema = manifest.get('schemaVersion') if isinstance(manifest, dict) else None
    expected_fields = 'schemaVersion dshVersion nodeVersion profiles' + (' extensions' if schema == 2 else '')
    if (type(schema) is not int or schema not in (1, 2) or not fields(manifest, expected_fields)
            or (schema == 2 and (not isinstance(manifest['extensions'], list) or len(manifest['extensions']) > 32))
            or not matches(version, manifest['dshVersion']) or not matches(node_version, manifest['nodeVersion'])
            or not isinstance(manifest['profiles'], list) or len(manifest['profiles']) > 64):
        raise ValueError('Expected deployment manifest schema version 1 or 2, exact DSH and Node.js versions, and Profiles.')
    seen = set()
    for profile in manifest['profiles']:
        if not fields(profile, 'name dependencies bundles'):
            raise ValueError('Invalid Profile in deployment manifest.')
        name, dependencies, bundles = profile['name'], profile['dependencies'], profile['bundles']
        if (not matches(r'[a-z0-9][a-z0-9_-]{0,63}', name) or reserved.fullmatch(name) or name in seen
                or not isinstance(dependencies, dict) or len(dependencies) > 512
                or not isinstance(bundles, list) or len(bundles) > 512
                or not all(valid_package(pkg) for pkg in dependencies)
                or not all(valid_package(pkg) for pkg in bundles) or len(set(bundles)) != len(bundles)):
            raise ValueError('Invalid or duplicate Profile, dependency or bundle in deployment manifest.')
        seen.add(name)
        directory = destination / 'data' / 'profiles' / name
        directory.mkdir(parents=True)
        package = {
            'private': True,
            'dependencies': {pkg: dependency_source(spec) for pkg, spec in dependencies.items()},
            'dsh': {'profile': {'bundles': bundles}},
        }
        (directory / 'package.json').write_text(json.dumps(package, indent=2) + '\n', encoding='utf-8')
        (directory / 'pnpm-workspace.yaml').write_text(
            'packages:\n  - .\nnodeLinker: hoisted\nautoInstallPeers: false\n'
            'packageImportMethod: copy\nmanagePackageManagerVersions: false\n', encoding='utf-8'
        )
    print(manifest['dshVersion'], manifest['nodeVersion'])


try:
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
except (OSError, ValueError, RecursionError) as error:
    sys.exit(f'Portable: {error}')
PY
}

portable_package_env() {
  local stage=$1 node_dir=$2 variable
  for variable in $(compgen -e); do
    case ${variable^^} in
      NPM_CONFIG_HTTPS_PROXY|NPM_CONFIG_HTTP_PROXY|NPM_CONFIG_PROXY|NPM_CONFIG_NOPROXY|NODE_EXTRA_CA_CERTS) ;;
      NPM_CONFIG_*|PNPM_*|COREPACK_*|NODE_*|DSH_*|GIT_*|NPM_TOKEN|NODE_AUTH_TOKEN|GITHUB_TOKEN|GH_TOKEN)
        unset "$variable" ;;
    esac
  done
  mkdir -p -- "$stage/.install/home"
  export HOME="$stage/.install/home"
  export XDG_CONFIG_HOME="$stage/.install/home"
  export XDG_CACHE_HOME="$stage/.install/home"
  export XDG_DATA_HOME="$stage/.install/home"
  export PATH="$node_dir/bin:$stage/node_modules/.bin:$PATH"
  export DSH_HOME="$stage/data"
  export NPM_CONFIG_USERCONFIG="$stage/.install/user.npmrc"
  export NPM_CONFIG_GLOBALCONFIG="$stage/.install/global.npmrc"
  export NPM_CONFIG_CACHE="$stage/.install/npm-cache"
  export NPM_CONFIG_REGISTRY='https://registry.npmjs.org/'
  export NPM_CONFIG_STRICT_SSL=true
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https
  export CI=true
  touch -- "$NPM_CONFIG_USERCONFIG" "$NPM_CONFIG_GLOBALCONFIG"
}

portable_install_command() {
  local node=$1 phase=$2
  shift 2
  portable_install_phase "$phase"
  "$node" - "$install_log" "$phase" "$@" <<'JS'
const fs = require('node:fs');
const { spawn } = require('node:child_process');
const { constants } = require('node:os');
const { createInterface } = require('node:readline');
const [log, phase, command, ...args] = process.argv.slice(2);
const logFd = fs.openSync(log, 'a');
const credentials = new Set();
for (const [name, value] of Object.entries(process.env)) {
  if (!value || !/^(?:https?_proxy|all_proxy|npm_config_(?:https?_proxy|proxy))$/i.test(name)) continue;
  try {
    const proxy = new URL(value.includes('://') ? value : `http://${value}`);
    for (const secret of [proxy.username, proxy.password]) {
      if (!secret) continue;
      credentials.add(secret);
      try { credentials.add(decodeURIComponent(secret)); } catch { /* Keep the encoded value. */ }
    }
  } catch {
    credentials.add(value);
  }
}
const secrets = [...credentials].sort((a, b) => b.length - a.length)
  .map(value => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
const secretPattern = secrets.length ? new RegExp(secrets.join('|'), 'g') : null;

function record(line, output) {
  const masked = secretPattern ? line.replace(secretPattern, '[redacted]') : line;
  const safe = masked.replace(/\b([a-z][a-z\d+.-]*:\/\/)[^\s/?#]*@/gi, '$1[redacted]@');
  fs.writeSync(logFd, `${safe}\n`);
  output?.write(`${safe}\n`);
}

const child = spawn(command, args, { stdio: ['ignore', 'pipe', 'pipe'] });
const started = Date.now();
let requests = 0;
for (const [stream, output] of [[child.stdout, process.stdout], [child.stderr, process.stderr]]) {
  createInterface({ input: stream }).on('line', line => {
    const http = /^npm http /.test(line);
    if (http) requests++;
    record(line, http ? null : output);
  });
}
const heartbeat = setInterval(() => {
  const elapsed = Math.floor((Date.now() - started) / 1000);
  const activity = requests ? `, npm HTTP events: ${requests}` : '';
  record(`[Install] ${phase} Still running (${elapsed}s${activity}).`, process.stdout);
}, 10000);
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));
child.on('error', error => record(error.message, process.stderr));
child.on('close', (code, signal) => {
  clearInterval(heartbeat);
  const status = code ?? (signal ? 128 + constants.signals[signal] : 1);
  if (status) record(`[Install] ${phase} Failed (exit ${status}).`, process.stderr);
  fs.closeSync(logFd);
  process.exitCode = status;
});
JS
}

portable_install_core() (
  local stage=$1 node_dir=$2 version=$3 pnpm_version=11.7.0
  local node="$node_dir/bin/node" npm_cli="$node_dir/lib/node_modules/npm/bin/npm-cli.js"
  local flags=(--ignore-scripts --engine-strict --include=optional --no-audit --no-fund --no-progress
    --loglevel=http --logs-max=0)
  portable_package_env "$stage" "$node_dir"
  cd -- "$stage"
  printf '{"private":true,"dependencies":{"@deepseek-ai/dsh":"%s","pnpm":"%s"}}\n' "$version" "$pnpm_version" > package.json
  portable_install_phase "Installing DSH $version and pnpm $pnpm_version."
  portable_install_command "$node" 'Resolving npm package metadata.' "$node" "$npm_cli" install --package-lock-only "${flags[@]}"
  portable_install_command "$node" 'Verifying the npm lockfile.' "$node" "$portable_tools/portable-manifest.cjs" verify-lock "$stage"
  portable_install_command "$node" 'Installing locked npm dependencies.' "$node" "$npm_cli" ci "${flags[@]}"
  portable_install_command "$node" 'Verifying native dependencies.' "$node" "$portable_tools/portable-manifest.cjs" verify-native "$stage"
  portable_install_phase 'Checking the installed DSH and pnpm versions.'
  [[ $("$stage/node_modules/.bin/dsh" --version) == "$version" ]] || portable_install_fail 'DSH version check failed.'
  [[ $("$stage/node_modules/.bin/pnpm" --version) == "$pnpm_version" ]] || portable_install_fail 'pnpm version check failed.'
)

portable_install_profiles() (
  local stage=$1 destination=$2 node_dir="$1/runtime/node" profile
  portable_package_env "$stage" "$node_dir"
  for profile in "$stage/data/profiles/"*; do
    [[ -d $profile ]] || continue
    cd -- "$profile"
    portable_install_command "$node_dir/bin/node" "Installing Profile ${profile##*/}." \
      "$stage/node_modules/.bin/pnpm" install --ignore-scripts --no-frozen-lockfile --reporter=append-only \
      --store-dir "$stage/cache/pnpm-store"
    portable_install_command "$node_dir/bin/node" "Verifying Profile ${profile##*/}." \
      "$node_dir/bin/node" "$portable_tools/portable-manifest.cjs" verify-profile "$stage" "$profile" "$destination"
  done
)

portable_deploy() (
  local destination=${1-} version= node_version= node_source= manifest= credentials= arch parent stage manifest_versions install_log=
  [[ -n $destination && $destination != --* ]] || portable_fail 'Deploy requires a destination. See portable.sh help.'
  shift
  while (( $# )); do
    [[ $# -ge 2 && -n $2 ]] || portable_fail "Missing value for $1."
    case $1 in
      --version) version=$2 ;;
      --node) node_version=$2 ;;
      --node-dir) node_source=$2 ;;
      --manifest) manifest=$2 ;;
      --credentials) credentials=$2 ;;
      *) portable_fail "Unknown deploy option: $1" ;;
    esac
    shift 2
  done
  if [[ -n $manifest ]]; then
    [[ -z $version && -z $node_version ]] || portable_fail 'Use either --manifest or --version with optional --node.'
    portable_require python3
  else
    portable_exact_version "$version" || portable_fail 'Specify an exact DSH version or --manifest.'
    [[ -z $node_version ]] || portable_node_version "$node_version" || portable_fail 'Expected --node X.Y.Z.'
  fi
  portable_require mktemp realpath
  if [[ -z $node_source ]]; then
    portable_require curl tar sha256sum
  else
    node_source=$(realpath -e -- "$node_source")
  fi
  arch=$(portable_linux_arch)
  [[ ! -L ${destination%/} ]] || portable_fail 'Deployment destination cannot be a symbolic link.'
  destination=$(realpath -m -- "$destination")
  parent=$(dirname -- "$destination")
  [[ $destination != / && -d $parent ]] || portable_fail 'The destination must have an existing parent directory.'
  if [[ -e $destination ]]; then
    [[ -d $destination && -z $(find "$destination" -mindepth 1 -maxdepth 1 -print -quit) ]] ||
      portable_fail "Choose a new or empty installation directory: $destination"
  fi
  stage=$(mktemp -d -- "$parent/.dsh-linux-deploy.XXXXXXXX")
  trap 'portable_finish_install_log "$?"; rm -rf -- "$stage"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  install_log=$(mktemp -- "$parent/.dsh-deploy-install.XXXXXXXX.log")
  portable_install_phase "Preparing deployment to $destination."
  mkdir -p -- "$stage"/{cache,config,data/profiles,workspace}
  if [[ -n $manifest ]]; then
    portable_install_phase 'Reading the deployment manifest.'
    manifest_versions=$(portable_prepare_manifest "$manifest" "$stage" 2> >(tee -a -- "$install_log" >&2))
    read -r version node_version <<< "$manifest_versions"
  fi
  portable_copy_tools "$stage"
  # Do not inherit Node runtime loaders while checking downloaded executables.
  unset NODE_OPTIONS NODE_PATH
  if [[ -n $node_source ]]; then
    portable_install_phase 'Checking and copying the supplied Node.js runtime.'
    portable_check_node "$node_source" "$node_version" "$arch"
    mkdir -- "$stage/runtime"
    cp -a -- "$node_source" "$stage/runtime/node"
    portable_check_node "$stage/runtime/node" "$node_version" "$arch"
  else
    mkdir -- "$stage/.node-download"
    portable_install_node "$stage/.node-download" "$node_version" "$arch"
    mv -T -- "$stage/.node-download/runtime" "$stage/runtime"
    rm -rf -- "$stage/.node-download"
  fi
  local node="$stage/runtime/node/bin/node" extensions="$stage/portable-tools/portable-extensions.cjs" status
  if [[ -n $manifest ]]; then "$node" "$extensions" validate "$manifest"; fi
  portable_install_core "$stage" "$stage/runtime/node" "$version"
  if [[ -n $manifest ]]; then
    portable_install_profiles "$stage" "$destination"
    "$node" "$extensions" install "$stage" "$manifest" || {
      status=$?
      if (( status != 2 )); then exit "$status"; fi
      portable_install_phase 'One or more extensions need attention. Run portable.sh doctor after deployment.'
    }
  fi
  if [[ -n $credentials ]]; then
    portable_require python3
    python3 "$portable_tools/portable-archive.py" restore-credentials "$credentials" "$stage"
  fi
  rm -rf -- "$stage/.install"
  # Renaming the staging tree refuses to replace a nonempty destination.
  portable_install_phase 'Publishing the installation.'
  mv -T -- "$stage" "$destination"
  trap - EXIT
  portable_finish_install_log 0
  printf 'Installed to %s\nStart with: bash %q start\n' "$destination" "$destination/portable-tools/linux/portable.sh"
)

portable_rollback_update() {
  local status=$? entry
  if [[ $committed == no && -d $backup ]]; then
    for entry in "${entries[@]}"; do
      [[ -e $backup/$entry ]] || continue
      if [[ -e $portable_root/$entry ]]; then
        mkdir -p -- "$stage/.failed/$(dirname -- "$entry")"
        mv -T -- "$portable_root/$entry" "$stage/.failed/$entry" || continue
      fi
      mv -T -- "$backup/$entry" "$portable_root/$entry" ||
        printf 'Portable: could not restore %s from %s\n' "$entry" "$backup" >&2
    done
  fi
  rm -rf -- "$stage"
  portable_finish_install_log "$status"
  return "$status"
}

portable_update() (
  local install_log=
  version=${1-}
  node_version=
  if [[ $# == 3 && $2 == --node ]]; then node_version=$3; elif [[ $# != 1 ]]; then
    portable_fail 'Usage: portable.sh update <version> [--node <version>]'
  fi
  portable_exact_version "$version" || portable_fail 'Specify an exact DSH version.'
  [[ -z $node_version ]] || portable_node_version "$node_version" || portable_fail 'Expected --node X.Y.Z.'
  portable_require_install
  portable_lock_install --exclusive
  unset NODE_OPTIONS NODE_PATH
  arch=$(portable_linux_arch)
  stage=$(mktemp -d -- "$portable_root/.dsh-linux-update.XXXXXXXX")
  committed=no
  backup=
  entries=(package.json package-lock.json node_modules)
  trap portable_rollback_update EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  install_log=$(mktemp -- "$portable_root/.dsh-update-install.XXXXXXXX.log")
  portable_install_phase "Preparing update to DSH $version."
  node_dir="$portable_root/runtime/node"
  if [[ -n $node_version ]]; then
    portable_require curl tar sha256sum
    portable_install_node "$stage" "$node_version" "$arch"
    node_dir="$stage/runtime/node"
    entries+=(runtime/node)
  fi
  portable_install_core "$stage" "$node_dir" "$version"
  portable_install_command "$node_dir/bin/node" 'Checking compatibility with installed Profiles.' \
    "$node_dir/bin/node" "$portable_tools/portable-manifest.cjs" check-profile-compatibility "$stage" "$portable_root"
  local extensions="$portable_tools/../portable-extensions.cjs"
  if [[ -f $extensions ]]; then
    "$node_dir/bin/node" "$extensions" doctor "$portable_root" ||
      portable_install_phase 'Extension checks need attention. Run portable.sh doctor after updating.'
  fi
  portable_install_phase 'Publishing the updated runtime.'
  mkdir -p -- "$portable_root/backup"
  backup=$(mktemp -d -- "$portable_root/backup/core-previous.XXXXXXXX")
  if [[ -n $node_version ]]; then mkdir -- "$backup/runtime"; fi
  for entry in "${entries[@]}"; do
    mv -T -- "$portable_root/$entry" "$backup/$entry"
    mv -T -- "$stage/$entry" "$portable_root/$entry"
  done
  committed=yes
  printf 'Updated DSH to %s\nPrevious runtime files: %s\n' "$version" "$backup"
)
