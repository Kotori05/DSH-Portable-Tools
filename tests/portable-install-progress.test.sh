#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
node=$(command -v node)
run=$(mktemp -d -t dsh-portable-install-test.XXXXXXXX)
trap 'rm -rf -- "$run"' EXIT
runtime="$run/fake runtime"
mkdir -p -- "$runtime"/{bin,lib/node_modules/npm/bin}
ln -s -- "$node" "$runtime/bin/node"
cat > "$runtime/lib/node_modules/npm/bin/npm-cli.js" <<'JS'
const fs = require('node:fs');
if (process.argv[2] === 'install') {
  console.error(`npm http fetch using ${process.env.HTTPS_PROXY}`);
  fs.writeFileSync('package-lock.json', '{"packages":{"":{}}}');
} else {
  if (process.env.PORTABLE_TEST_FAIL !== 'yes') {
    fs.mkdirSync('node_modules/.bin', { recursive: true });
    fs.writeFileSync('node_modules/.bin/dsh', '#!/bin/sh\nprintf "1.2.3\\n"\n', { mode: 0o755 });
    fs.writeFileSync('node_modules/.bin/pnpm', '#!/bin/sh\nprintf "11.7.0\\n"\n', { mode: 0o755 });
  } else {
    console.error(`npm http fetch using ${process.env.NPM_CONFIG_PROXY}`);
    setTimeout(() => {
      console.error('npm error simulated registry failure: fixtureProxyUser and fixture#ProxyPass');
      process.exitCode = 23;
    }, 10500);
  }
}
JS
encoded_password=$(printf 'fixture%%%sProxyPass' 23)
export HTTPS_PROXY="http://fixtureProxyUser:${encoded_password}@proxy.example.invalid:8765"
export NPM_CONFIG_PROXY="$HTTPS_PROXY"

set +e
PORTABLE_TEST_FAIL=yes bash "$repo/linux/portable.sh" deploy "$run/failed target" --version 1.2.3 --node-dir "$runtime" > "$run/failed.out" 2>&1
status=$?
set -e
[[ $status == 23 && ! -e "$run/failed target" ]]
shopt -s nullglob
stages=("$run/".dsh-linux-deploy.*)
logs=("$run/".dsh-deploy-install.*.log)
[[ ${#stages[@]} == 0 && ${#logs[@]} == 1 ]]
log=${logs[0]}
[[ $(stat -c %a -- "$log") == 600 ]]
grep -Fq -- "Log: $log" "$run/failed.out"
grep -Fq 'Resolving npm package metadata.' "$run/failed.out"
grep -Fq 'Installing locked npm dependencies. Still running (' "$run/failed.out"
grep -Fq 'npm HTTP events: 1' "$run/failed.out"
grep -Fq 'simulated registry failure' "$log"
grep -Fq 'http://[redacted]@proxy.example.invalid:8765' "$log"
if grep -Eq 'fixtureProxyUser|fixture(%23|#)ProxyPass' "$log" "$run/failed.out"; then
  printf 'Proxy credentials were exposed.\n' >&2
  exit 1
fi

bash "$repo/linux/portable.sh" deploy "$run/DeepSeekHarness" --version 1.2.3 --node-dir "$runtime" > "$run/successful.out" 2>&1
[[ -x "$run/DeepSeekHarness/node_modules/.bin/dsh" && ! -e "$run/DeepSeekHarness/.install" ]]
stages=("$run/".dsh-linux-deploy.*)
logs=("$run/".dsh-deploy-install.*.log)
[[ ${#stages[@]} == 0 && ${#logs[@]} == 1 && ${logs[0]} == "$log" ]]
grep -Fq 'Publishing the installation.' "$run/successful.out"
printf '%s\n' 'Linux deployment progress, failure-log retention, and proxy redaction passed.'
