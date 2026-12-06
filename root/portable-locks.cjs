const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
const text = require('./portable-i18n.cjs');

function loadYaml() {
  try {
    return require('yaml');
  } catch (error) {
    if (error.code !== 'MODULE_NOT_FOUND') throw error;
    return createRequire(require.resolve('@deepseek-ai/dsh-plugin-manager/operations'))('yaml');
  }
}

const yaml = loadYaml();

const dependencyFields = ['dependencies', 'optionalDependencies', 'devDependencies'];
const packageName = /^(?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*$/i;
const ordinarySpec = /^[a-z0-9.*~^<>=| +_-]+$/i;
const githubSpec = /^github:[a-z0-9_.-]+\/[a-z0-9_.-]+(?:#[a-z0-9_./-]+)?$/i;
const publicTarball = /^https:\/\/(?:registry\.npmjs\.org\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+\/-\/[a-z0-9_.+-]+\.tgz|codeload\.github\.com\/[a-z0-9_.-]+\/[a-z0-9_.-]+\/tar\.gz\/[0-9a-f]{40})$/i;

function readJson(file) {
  return JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
}

function readProfile(dir, lockFile = path.join(dir, 'pnpm-lock.yaml')) {
  const manifest = readJson(path.join(dir, 'package.json'));
  const lockExists = fs.existsSync(lockFile);
  let lock;
  let lockProblem;
  if (lockExists) {
    try {
      lock = yaml.parse(fs.readFileSync(lockFile, 'utf8'));
      const importer = lock?.importers?.['.'];
      if (!importer) throw new Error(text('No root importer in the pnpm lockfile.'));
      for (const field of dependencyFields) {
        const declared = manifest[field] || {};
        const locked = importer[field] || {};
        if (Object.keys(declared).length !== Object.keys(locked).length || Object.entries(declared).some(
          ([name, spec]) => spec !== locked[name]?.specifier || typeof locked[name].version !== 'string'
        )) throw new Error(text('Profile {field} do not match the pnpm lockfile.', { field }));
      }
    } catch (error) {
      lock = undefined;
      lockProblem = error.message.split(/\r?\n/)[0];
    }
  }
  return { manifest, lock, lockExists, lockProblem };
}

function checkProfile(dir) {
  const { manifest, lock, lockExists, lockProblem } = readProfile(dir);
  const wanted = Object.assign({}, manifest.dependencies, manifest.devDependencies);
  const optional = manifest.optionalDependencies || {};
  for (const name of Object.keys(optional)) delete wanted[name];
  const modules = path.join(dir, 'node_modules');
  const missing = [];
  const installed = new Map();
  for (const name of Object.keys(wanted)) {
    if (!packageName.test(name)) throw new Error(text('Invalid package name in the Web profile manifest.'));
    try {
      const pkg = readJson(path.join(modules, name, 'package.json'));
      if (!pkg.version) throw new Error(text('package version is missing'));
      const ref = lock?.importers['.'].dependencies?.[name]?.version ?? lock?.importers['.'].devDependencies?.[name]?.version;
      const version = ref?.match(/^(\d+\.\d+\.\d+(?:[-+][a-z0-9.+-]+)?)(?:\(|$)/i)?.[1];
      if (version && pkg.version !== version) throw new Error(text('expected {expected}, found {actual}', { expected: version, actual: pkg.version }));
      installed.set(name, pkg);
    } catch (error) {
      missing.push(`${name} (${error.code === 'ENOENT' ? text('missing or broken link') : error.message})`);
    }
  }
  for (const name of manifest.dsh?.profile?.bundles ?? []) {
    if (!packageName.test(name)) throw new Error(text('Invalid bundle name in the Web profile manifest.'));
    if (Object.hasOwn(wanted, name) && !installed.has(name)) continue;
    const local = path.join(modules, name);
    const shipped = path.join(__dirname, 'node_modules', name);
    const dirToCheck = installed.has(name) || fs.existsSync(path.join(local, 'package.json')) ? local : shipped;
    try {
      const pkg = installed.get(name) || readJson(path.join(dirToCheck, 'package.json'));
      const patches = [pkg.dsh?.bundle?.patch].flat();
      if (!patches.length || patches.some(file => typeof file !== 'string' || !fs.statSync(path.resolve(dirToCheck, file)).isFile())) {
        throw new Error('missing bundle patch');
      }
    } catch {
      missing.push(`${name} (${text('selected bundle files missing')})`);
    }
  }
  let storeDir;
  try {
    const metadata = yaml.parse(fs.readFileSync(path.join(modules, '.modules.yaml'), 'utf8'));
    if (typeof metadata?.storeDir === 'string') storeDir = metadata.storeDir;
  } catch {
    // Older archives omit this file. A malformed file follows the same repair path.
  }
  return {
    hasDependencies: Object.keys(wanted).length + Object.keys(optional).length > 0,
    storeDir,
    lockExists,
    lockUsable: Boolean(lock),
    lockProblem,
    missing,
  };
}

function assertFields(value, fields) {
  if (!value || typeof value !== 'object' || Array.isArray(value) || Object.keys(value).some(key => !fields.includes(key))) {
    throw new Error(text('Unsupported lockfile structure.'));
  }
}

function assertPortablePnpmValue(value) {
  if (value && typeof value === 'object') {
    for (const [key, item] of Object.entries(value)) {
      assertPortablePnpmValue(key);
      assertPortablePnpmValue(item);
    }
  } else if (typeof value === 'string') {
    const stripped = value.replace(/https:\/\/[a-z0-9@_./+-]+/gi, url => {
      if (!publicTarball.test(url)) throw new Error(text('Lockfile contains a non-public artifact URL.'));
      return 'public-artifact-url';
    });
    if (!/^[a-z0-9_@./ ()*~^<>=|!,+-]*$/i.test(stripped) && !githubSpec.test(stripped)) {
      throw new Error(text('Lockfile contains a non-portable value.'));
    }
    if (/(?:^|[ (])(?:\/|\.\.?\/)/.test(stripped)) {
      throw new Error(text('Lockfile contains a local path.'));
    }
  }
}

function exportProfileLock(dir) {
  const { manifest, lock } = readProfile(dir);
  if (!lock || Object.keys(manifest.devDependencies || {}).length) throw new Error(text('Lockfile does not match the exportable manifest.'));
  assertFields(lock, ['lockfileVersion', 'settings', 'importers', 'packages', 'snapshots']);
  assertFields(lock.settings, ['autoInstallPeers', 'excludeLinksFromLockfile']);
  assertFields(lock.importers, ['.']);
  assertFields(lock.importers['.'], ['dependencies', 'optionalDependencies']);
  if (String(lock.lockfileVersion) !== '9.0' || lock.settings.autoInstallPeers !== false) {
    throw new Error(text('Lockfile settings differ from the packaged workspace.'));
  }
  for (const item of Object.values(lock.packages || {})) {
    assertFields(item, ['resolution', 'version', 'engines', 'cpu', 'os', 'libc', 'hasBin', 'peerDependencies', 'peerDependenciesMeta', 'deprecated']);
    assertFields(item.resolution, ['integrity', 'tarball', 'gitHosted']);
    if (item.resolution.tarball && !publicTarball.test(item.resolution.tarball)) throw new Error(text('Non-public artifact URL.'));
    // Registry notices are not needed to reconstruct the graph.
    delete item.deprecated;
  }
  for (const item of Object.values(lock.snapshots || {})) {
    assertFields(item, ['dependencies', 'optionalDependencies', 'transitivePeerDependencies', 'optional']);
  }
  assertPortablePnpmValue(lock);
  return yaml.stringify(lock, { lineWidth: 0 });
}

function exportOpenAlex(dir) {
  const manifest = readJson(path.join(dir, 'package.json'));
  const lock = readJson(path.join(dir, 'package-lock.json'));
  const name = '@cyanheads/openalex-mcp-server';
  const spec = manifest.dependencies?.[name];
  assertFields(manifest.dependencies, [name]);
  if (Object.keys(manifest.devDependencies || {}).length || Object.keys(manifest.optionalDependencies || {}).length ||
    !spec || !ordinarySpec.test(spec) || lock.lockfileVersion !== 3 || lock.packages?.['']?.dependencies?.[name] !== spec ||
    !lock.packages[`node_modules/${name}`]) throw new Error(text('OpenAlex manifests are not a matching npm project.'));
  const safeManifest = { name: 'openalex', version: '1.0.0', private: true, dependencies: { [name]: spec } };
  const safeLock = { name: safeManifest.name, version: safeManifest.version, lockfileVersion: 3, requires: true, packages: {} };
  safeLock.packages[''] = { name: safeManifest.name, version: safeManifest.version, dependencies: safeManifest.dependencies };
  const fields = ['version', 'resolved', 'integrity', 'dev', 'optional', 'devOptional', 'peer', 'inBundle', 'hasInstallScript',
    'hasShrinkwrap', 'dependencies', 'optionalDependencies', 'peerDependencies', 'peerDependenciesMeta', 'bin', 'engines', 'os', 'cpu', 'libc'];
  for (const [key, item] of Object.entries(lock.packages)) {
    if (!key) continue;
    if (!/^(?:node_modules\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+)(?:\/node_modules\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+)*$/i.test(key) ||
      item.link || !item.resolved || !publicTarball.test(item.resolved) || !/^sha(?:1|256|384|512)-[a-z0-9+/=]+$/i.test(item.integrity)) {
      throw new Error(text('OpenAlex lockfile contains a dependency outside the public npm graph.'));
    }
    const safe = {};
    for (const field of fields) {
      if (!Object.hasOwn(item, field)) continue;
      assertPortablePnpmValue(item[field]);
      safe[field] = item[field];
    }
    safeLock.packages[key] = safe;
  }
  return {
    manifest: JSON.stringify(safeManifest, null, 2) + '\n',
    lock: JSON.stringify(safeLock, null, 2) + '\n',
  };
}

module.exports = { readProfile, checkProfile };

if (require.main === module) {
  try {
    const [mode, dir] = process.argv.slice(2);
    const result = mode === 'inspect' ? JSON.stringify(checkProfile(dir))
      : mode === 'export-profile' ? exportProfileLock(dir)
        : mode === 'export-openalex' ? JSON.stringify(exportOpenAlex(dir)) : undefined;
    if (result === undefined) throw new Error(text('Unknown lockfile operation.'));
    // Keep native stdout readable under Windows PowerShell 5.1 legacy code pages.
    const output = mode === 'export-profile' ? result : result.replace(/[^\x00-\x7f]/g, char =>
      `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`);
    process.stdout.write(output);
  } catch (error) {
    console.error(`[Portable] ${error.message}`);
    process.exitCode = 1;
  }
}
