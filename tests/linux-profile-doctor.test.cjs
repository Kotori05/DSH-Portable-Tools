const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { createRequire } = require('node:module');
const { test } = require('node:test');
const { checkWebStartup, doctorProfiles } = require('../linux/portable-manifest.cjs');

function put(file, value) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, typeof value === 'string' ? value : JSON.stringify(value));
}

function packageAt(dir, name, fields) {
  put(path.join(dir, name, 'package.json'), { name, version: '1.0.0', ...fields });
}

function stageBoot(root) {
  assert.ok(process.env.DSH_INSTALL_DIR, 'Set DSH_INSTALL_DIR to the installed @deepseek-ai/dsh package.');
  const manifest = directory => JSON.parse(fs.readFileSync(path.join(directory, 'package.json'), 'utf8'));
  const cli = fs.realpathSync(process.env.DSH_INSTALL_DIR);
  const installed = manifest(cli);
  assert.equal(installed.name, '@deepseek-ai/dsh');
  const staged = new Set();
  const stage = (name, from, optional = false) => {
    if (staged.has(name)) return;
    const search = createRequire(path.join(from, 'package.json')).resolve.paths(name);
    const source = search.map(base => path.join(base, name)).find(dir => fs.existsSync(path.join(dir, 'package.json')));
    if (!source && optional) return;
    assert.ok(source, `The DSH runtime must ship ${name}.`);
    staged.add(name);
    fs.cpSync(fs.realpathSync(source), path.join(root, 'node_modules', name), {
      recursive: true,
      filter: file => path.basename(file) !== 'node_modules',
    });
    const pkg = manifest(source);
    for (const dep of Object.keys(pkg.dependencies ?? {})) stage(dep, source);
    for (const peer of Object.keys(pkg.peerDependencies ?? {})) stage(peer, source, pkg.peerDependenciesMeta?.[peer]?.optional);
  };
  stage('@deepseek-ai/dsh-app-boot', cli);
  return installed.version;
}

test('Linux Profile doctor uses the portable runtime and handles archive omissions', async t => {
  const testsDirectory = fs.realpathSync(__dirname);
  const root = fs.mkdtempSync(path.join(testsDirectory, 'doctor-fixture-'));
  t.after(() => {
    assert.equal(path.dirname(root), testsDirectory);
    assert.match(path.basename(root), /^doctor-fixture-/);
    fs.rmSync(root, { recursive: true, force: true });
  });
  async function check() {
    const lines = [];
    const code = await doctorProfiles(root, line => lines.push(line));
    return { code, output: lines.join('\n') };
  }
  assert.deepEqual(await check(), { code: 0, output: '[OK] No Profile package manifests found.' });

  const version = stageBoot(root);
  const core = path.join(root, 'node_modules');
  const prereleaseRange = `<${Number(version.split('.')[0]) + 1}.0.0`;
  packageAt(core, '@deepseek-ai/dsh', { version, dependencies: { 'host-carrier': '1.0.0' } });
  packageAt(core, 'pnpm', { version: '11.7.0' });
  const startupLines = [];
  const emitStartup = line => startupLines.push(line);
  await checkWebStartup(root, emitStartup);
  assert.match(startupLines.join('\n'), /\[CONFIG\] Web Profile manifest \| INFO .*Using the built-in Web Profile/);
  packageAt(core, 'host-carrier', { dependencies: { '@deepseek-ai/dsh-fixture-peer': version } });
  packageAt(path.join(core, 'host-carrier', 'node_modules'), '@deepseek-ai/dsh-fixture-peer', { version });
  const frontend = path.join(core, '@deepseek-ai', 'dsh-web-frontend');
  packageAt(core, '@deepseek-ai/dsh-web-frontend', { exports: { './dist/*': './dist/*' } });
  put(path.join(frontend, 'dist', 'index.html'), '<script type="module" src="./assets/index.js"></script>');
  put(path.join(frontend, 'dist', 'assets', 'index.js'), [
    'throw new Error("doctor must not execute the frontend")',
    'const shared={react:R,"react/jsx-runtime":J,"react-dom":D,"react-dom/client":C};',
    'R.useTransition=()=>{};R.version="18.3.1";',
    'const renderer={version:"18.3.1",rendererPackageName:"react-dom"};',
  ].join('\n'));
  const profile = path.join(root, 'data', 'profiles', 'web');
  const modules = path.join(profile, 'node_modules');
  const plugin = path.join(modules, 'fixture-plugin');
  const profileManifest = { dependencies: { 'fixture-plugin': '1.0.0' }, dsh: { profile: { bundles: ['fixture-plugin'] } } };
  const pluginManifest = {
    main: 'entry.cjs',
    dsh: { bundle: { patch: 'cordis.patch.yml' }, client: { platform: 'web' } },
    peerDependencies: {
      '@deepseek-ai/dsh': prereleaseRange,
      '@deepseek-ai/dsh-fixture-peer': prereleaseRange,
      react: '^18.2.0',
      'react-dom': '^18.2.0',
      'missing-optional': '^1.0.0',
      'installed-optional': '^2.0.0',
    },
    peerDependenciesMeta: { 'missing-optional': { optional: true }, 'installed-optional': { optional: true } },
  };
  put(path.join(profile, 'package.json'), profileManifest);
  put(path.join(plugin, 'entry.cjs'), 'throw new Error("doctor must not execute plugins")');
  put(path.join(plugin, 'cordis.patch.yml'), '[]');
  packageAt(modules, 'fixture-plugin', pluginManifest);
  packageAt(modules, 'installed-optional', {});
  packageAt(modules, 'react', { version: '19.0.0' });
  const lockPath = path.join(profile, 'pnpm-lock.yaml');
  const metadataPath = path.join(modules, '.modules.yaml');
  const integrity = `sha512-${createHash('sha512').update('fixture').digest('base64')}`;
  const lock = {
    lockfileVersion: '9.0',
    importers: { '.': { dependencies: { 'fixture-plugin': { specifier: '1.0.0', version: '1.0.0' } } } },
    packages: { 'fixture-plugin@1.0.0': { resolution: { integrity } } },
    snapshots: { 'fixture-plugin@1.0.0': {} },
  };

  await t.test('offline plugin Profile omits pnpm state and recovery lock', async () => {
    const before = fs.readFileSync(path.join(profile, 'package.json'));
    const result = await check();
    assert.equal(result.code, 0, result.output);
    assert.match(result.output, /offline archive can omit its recovery lock/i);
    assert.match(result.output, /pnpm modules metadata is absent/i);
    assert.match(result.output, /\[WARN\].*requires peer installed-optional@\^2.0.0, found 1.0.0/);
    assert.doesNotMatch(result.output, /missing-optional|requires peer react/);
    assert.deepEqual(fs.readFileSync(path.join(profile, 'package.json')), before);
  });

  await t.test('valid locks and metadata paths pass, stale paths remain diagnostic', async () => {
    const storeDir = path.join(root, 'cache', 'pnpm-store', 'v11');
    const virtualStoreDir = path.join(modules, '.pnpm');
    fs.mkdirSync(storeDir, { recursive: true });
    put(lockPath, lock);
    put(path.join(virtualStoreDir, 'lock.yaml'), lock);
    put(metadataPath, { storeDir, virtualStoreDir: '.pnpm' });
    let result = await check();
    assert.equal(result.code, 0, result.output);
    assert.match(result.output, /\[OK\].*integrity fields checked/);
    assert.match(result.output, /\[OK\].*pnpm storeDir/);
    assert.match(result.output, /\[OK\].*pnpm virtualStoreDir/);
    put(metadataPath, { storeDir: path.join(root, 'old-cache'), virtualStoreDir: '../outside-store' });
    result = await check();
    assert.equal(result.code, 0, result.output);
    assert.match(result.output, /\[WARN\].*storeDir .* outside/);
    assert.match(result.output, /\[WARN\].*virtualStoreDir .* outside/);
  });

  await t.test('Web startup reports Profile config and lock state without modifying files', async () => {
    const patch = path.join(profile, 'cordis.patch.yml');
    const workspace = path.join(profile, 'pnpm-workspace.yaml');
    put(patch, '[]\n');
    put(workspace, 'nodeLinker: hoisted\n');
    put(metadataPath, { storeDir: path.join(root, 'cache', 'pnpm-store', 'v11'), virtualStoreDir: '.pnpm' });
    startupLines.length = 0;
    await checkWebStartup(root, emitStartup);
    const output = startupLines.join('\n');
    assert.match(output, /ROOT     = /);
    assert.match(output, /pnpm     = 11\.7\.0/);
    assert.match(output, /\[CONFIG\] Web Profile patch \| OK/);
    assert.match(output, /\[CONFIG\] Web Profile manifest \| OK/);
    assert.match(output, /\[CONFIG\] Web Profile workspace \| OK/);
    assert.match(output, /\[PNPM\] OK \| pnpm-lock\.yaml importer/);
    assert.match(output, /\[PNPM\] OK \| pnpm storeDir/);
    assert.equal(fs.readFileSync(patch, 'utf8'), '[]\n');
    put(patch, 'invalid');
    await assert.rejects(() => checkWebStartup(root, emitStartup), /Fix the Web Profile cordis\.patch\.yml/);
    put(patch, '[]\n');
  });

  await t.test('lock corruption, selected patch failures and required peers fail', async () => {
    const brokenLock = structuredClone(lock);
    brokenLock.packages['fixture-plugin@1.0.0'].resolution.integrity = 'sha512-broken';
    put(lockPath, brokenLock);
    put(path.join(plugin, 'cordis.patch.yml'), 'invalid');
    packageAt(modules, '@deepseek-ai/dsh-fixture-peer', { version: '99.0.0' });
    packageAt(modules, 'fixture-plugin', { ...pluginManifest, peerDependencies: {
      ...pluginManifest.peerDependencies, 'missing-required': '^1.0.0', react: '^19.0.0', 'react-dom': '^19.0.0',
    } });
    const result = await check();
    assert.equal(result.code, 1, result.output);
    assert.match(result.output, /\[FAIL\].*Invalid lockfile integrity/);
    assert.match(result.output, /\[FAIL\].*Selected bundle .* top-level YAML array/);
    assert.match(result.output, /\[FAIL\].*missing peer missing-required/);
    assert.match(result.output, /\[FAIL\].*requires peer @deepseek-ai\/dsh-fixture-peer@.*found 99.0.0/);
    assert.match(result.output, /\[FAIL\].*requires peer react@.*found 18.3.1 in the shared browser module table/);
    assert.match(result.output, /\[FAIL\].*requires peer react-dom@.*found 18.3.1 in the shared browser module table/);
  });

  await t.test('reports an installed dependency under the wrong package identity', async () => {
    put(lockPath, lock);
    packageAt(modules, 'fixture-plugin', { name: 'unrelated' });
    const result = await check();
    assert.equal(result.code, 1, result.output);
    assert.match(result.output, /\[FAIL\].*Invalid package identity .* expected fixture-plugin/);
  });
});
