const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
const { pathToFileURL } = require('node:url');
const { isDeepStrictEqual } = require('node:util');

const readJson = file => JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
const publicTarball = /^https:\/\/registry\.npmjs\.org\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+\/-\/[a-z0-9_.+-]+\.tgz$/i;
const dshPackage = root => path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json');

function coreLock(root) {
  const lock = readJson(path.join(root, 'package-lock.json'));
  if (!lock.packages?.['']) throw new Error('Core npm lockfile is missing its root package.');
  return Object.entries(lock.packages).filter(([name]) => name);
}

function verifyLock(root) {
  for (const [name, pkg] of coreLock(root)) {
    if (pkg.link || (!pkg.inBundle && (!publicTarball.test(pkg.resolved) || !pkg.integrity))) {
      throw new Error(`Expected an integrity-pinned public npm artifact for ${name}`);
    }
  }
}

function verifyNative(root) {
  for (const [name, pkg] of coreLock(root)) {
    const packageName = name.split('node_modules/').at(-1);
    if (packageName !== 'koffi' && packageName !== 'node-pty') continue;
    const directory = path.join(root, name);
    if (pkg.optional && !fs.existsSync(directory)) continue;
    require(directory);
  }
}

function isWithin(root, file) {
  const relative = path.relative(root, file);
  return !path.isAbsolute(relative) && relative !== '..' && !relative.startsWith(`..${path.sep}`);
}

function containedPath(root, file) {
  const resolved = fs.realpathSync(file);
  if (!isWithin(root, resolved)) throw new Error(`Path escapes the Portable installation: ${file}`);
  return resolved;
}

async function profileContext(coreRoot) {
  const anchor = dshPackage(coreRoot);
  const fromDsh = createRequire(anchor);
  const entry = containedPath(coreRoot, fromDsh.resolve('@deepseek-ai/dsh-app-boot'));
  const boot = await import(pathToFileURL(entry));
  return { anchor, boot, version: readJson(anchor).version };
}

function checkCompatibility({ boot, version }, pkg) {
  const issue = boot.evaluatePluginCompatibility(pkg, {}, version);
  if (issue) throw new Error(boot.pluginCompatibilityWarning(issue));
}

async function verifyProfile(root, directory, destination) {
  const context = await profileContext(root);
  const manifest = readJson(path.join(directory, 'package.json'));
  for (const [name, spec] of Object.entries(manifest.dependencies)) {
    const file = containedPath(root, path.join(directory, 'node_modules', name, 'package.json'));
    const pkg = readJson(file);
    if (pkg.name !== name || !pkg.version || (!spec.startsWith('https://') && spec !== pkg.version)) {
      throw new Error(`Package identity does not match ${name}@${spec}`);
    }
    checkCompatibility(context, pkg);
  }
  const { boot, anchor } = context;
  const profile = boot.loadProfileDirectory('dsh', directory, anchor, { userLayer: false });
  if (profile.skippedBundles.length) {
    throw new Error(profile.skippedBundles.map(item => `${item.packageName}: ${item.reason}`).join('\n'));
  }
  if (manifest.dsh.profile.bundles.some(name => !profile.layers.some(layer => layer.packageName === name))) {
    throw new Error('DSH did not load all requested Profile bundles.');
  }
  for (const layer of profile.layers) {
    containedPath(root, layer.packageDir);
    for (const patch of layer.patchPaths) containedPath(root, patch);
  }

  const { relocateProfileMetadata } = require(path.join(root, 'portable-tools', 'portable-locks.cjs'));
  relocateProfileMetadata(root, directory, destination);
}

async function checkInstalledProfiles(coreRoot, installedRoot) {
  const directory = path.join(installedRoot, 'data', 'profiles');
  if (!fs.existsSync(directory)) return;
  const context = await profileContext(coreRoot);
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const profile = path.join(directory, entry.name);
    const manifestPath = path.join(profile, 'package.json');
    if (!fs.existsSync(manifestPath)) continue;
    const manifest = readJson(manifestPath);
    for (const name of Object.keys(manifest.dependencies ?? {})) {
      const file = path.join(profile, 'node_modules', name, 'package.json');
      if (fs.existsSync(file)) checkCompatibility(context, readJson(file));
    }
  }
}

const dependencyFields = ['dependencies', 'devDependencies', 'optionalDependencies'];
const packageName = /^(?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*$/i;
const namedRef = /^((?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*)@(.+)$/i;
const githubTarball = /^https:\/\/codeload\.github\.com\/[a-z0-9_.-]+\/[a-z0-9_.-]+\/tar\.gz\/[0-9a-f]{40}$/i;
const isRecord = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const isDshPeer = name => name === '@deepseek-ai/dsh' || name.startsWith('@deepseek-ai/dsh-');

function optionalFile(file, read) {
  try {
    fs.lstatSync(file);
  } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
  return read(file);
}

function readInstalled(name, directory, boundary, semver) {
  const file = containedPath(boundary, path.join(directory, 'package.json'));
  const pkg = readJson(file);
  if (pkg?.name !== name || typeof pkg.version !== 'string' || !semver.valid(pkg.version)) {
    throw new Error(`Invalid package identity at ${directory}, expected ${name} with a semantic version.`);
  }
  return { pkg, file };
}

function lockRef(name, ref) {
  // Peer qualifiers belong to a snapshot, whereas packages hold the base resolution.
  const raw = ref.replace(/^npm:/, '');
  const base = raw.split('(', 1)[0];
  const alias = base.match(namedRef);
  return { snapshot: alias ? raw : `${name}@${raw}`, key: alias ? base : `${name}@${base}`, version: alias?.[2] ?? base };
}

function validIntegrity(value) {
  if (typeof value !== 'string') return false;
  const sizes = { sha1: 20, sha256: 32, sha384: 48, sha512: 64 };
  return value.trim().split(/\s+/).every(token => {
    const match = /^(sha1|sha256|sha384|sha512)-([A-Za-z0-9+/]+={0,2})(?:\?\S+)?$/.exec(token);
    return match && Buffer.from(match[2], 'base64').toString('base64').replace(/=+$/, '') === match[2].replace(/=+$/, '')
      && Buffer.from(match[2], 'base64').length === sizes[match[1]];
  });
}

function checkProfileLock(dir, manifest, hasDependencies, context, report) {
  const file = path.join(dir, 'pnpm-lock.yaml');
  const lock = optionalFile(file, context.readYaml);
  if (lock === undefined) {
    if (hasDependencies) report('WARN', 'pnpm-lock.yaml is absent. An offline archive can omit its recovery lock.');
    else report('INFO', 'No pnpm-lock.yaml or declared Profile dependencies.');
    return undefined;
  }
  if (String(lock?.lockfileVersion) !== '9.0' || !isRecord(lock.importers?.['.'])) {
    throw new Error('Invalid or unsupported pnpm-lock.yaml. Expected lockfile version 9.0 and the root importer.');
  }
  const packages = lock.packages ?? {};
  const snapshots = lock.snapshots ?? {};
  if (!isRecord(packages) || !isRecord(snapshots)) throw new Error('Invalid packages or snapshots in pnpm-lock.yaml.');
  const importer = lock.importers['.'];
  for (const field of dependencyFields) {
    const declared = manifest[field] ?? {};
    const locked = importer[field] ?? {};
    if (!isRecord(locked) || Object.keys(declared).length !== Object.keys(locked).length || Object.entries(declared).some(
      ([name, spec]) => locked[name]?.specifier !== spec || typeof locked[name]?.version !== 'string',
    )) throw new Error(`Profile ${field} differ from the root importer in pnpm-lock.yaml.`);
  }
  for (const [key, item] of Object.entries(packages)) {
    const resolution = item?.resolution;
    if (!isRecord(resolution)) throw new Error(`Missing lockfile resolution for ${key}.`);
    if (Object.hasOwn(resolution, 'integrity') && !validIntegrity(resolution.integrity)) {
      throw new Error(`Invalid lockfile integrity for ${key}.`);
    }
    const version = key.match(namedRef)?.[2];
    if ((context.semver.valid(version) || publicTarball.test(resolution.tarball) || githubTarball.test(resolution.tarball))
        && !resolution.integrity) throw new Error(`Missing lockfile integrity for ${key}.`);
  }
  const checkEdges = (entries, from) => {
    if (!isRecord(entries)) throw new Error(`Invalid lockfile dependency map for ${from}.`);
    for (const [name, ref] of Object.entries(entries)) {
      if (!packageName.test(name) || typeof ref !== 'string' || !ref.trim()) throw new Error(`Invalid lockfile reference in ${from}.`);
      if (ref.startsWith('link:')) continue;
      const { key, snapshot } = lockRef(name, ref);
      if (!Object.hasOwn(packages, key) || !Object.hasOwn(snapshots, snapshot)) {
        throw new Error(`Unresolved lockfile reference ${snapshot} in ${from}.`);
      }
    }
  };
  for (const field of dependencyFields) {
    checkEdges(Object.fromEntries(Object.entries(importer[field] ?? {}).map(([name, item]) => [name, item.version])), '.');
  }
  for (const [key, snapshot] of Object.entries(snapshots)) {
    if (!isRecord(snapshot) || !Object.hasOwn(packages, key.split('(', 1)[0])) throw new Error(`Invalid lockfile snapshot ${key}.`);
    checkEdges(snapshot.dependencies ?? {}, key);
    checkEdges(snapshot.optionalDependencies ?? {}, key);
  }
  report('OK', 'pnpm-lock.yaml importer, dependency references and integrity fields checked.');
  return lock;
}

function checkPnpmPaths(root, dir, hasDependencies, lock, readYaml, report) {
  const modules = path.join(dir, 'node_modules');
  const metadata = optionalFile(path.join(modules, '.modules.yaml'), readYaml);
  if (metadata === undefined) {
    if (hasDependencies) report('INFO', 'pnpm modules metadata is absent. Offline archives omit this file.');
  } else if (!isRecord(metadata)) {
    throw new Error('Invalid pnpm modules metadata.');
  }
  const store = metadata?.storeDir;
  if (typeof store === 'string' && path.isAbsolute(store)) {
    const expected = path.join(root, 'cache', 'pnpm-store');
    const actual = fs.existsSync(store) ? fs.realpathSync(store) : store;
    if (!isWithin(expected, actual)) report('WARN', `pnpm storeDir ${store} is outside ${expected}.`);
    else if (!fs.statSync(store, { throwIfNoEntry: false })?.isDirectory()) report('WARN', `pnpm storeDir ${store} is unavailable.`);
    else report('OK', `pnpm storeDir ${store}`);
  } else if (metadata) {
    report('WARN', 'pnpm storeDir is missing or is not an absolute path.');
  }
  const virtual = metadata?.virtualStoreDir ?? '.pnpm';
  if (typeof virtual !== 'string' || !virtual.trim()) throw new Error('Invalid pnpm virtualStoreDir.');
  const location = path.resolve(modules, virtual);
  const exists = fs.statSync(location, { throwIfNoEntry: false })?.isDirectory();
  if (!isWithin(modules, location) || (exists && !isWithin(modules, fs.realpathSync(location)))) {
    throw new Error(`pnpm virtualStoreDir ${location} is outside the Profile node_modules tree.`);
  }
  if (!exists) {
    if (metadata?.nodeLinker === 'hoisted') report('INFO', `pnpm virtualStoreDir ${location} is absent in a hoisted layout.`);
    else if (metadata) report('WARN', `pnpm virtualStoreDir ${location} is unavailable.`);
    return;
  }
  report('OK', `pnpm virtualStoreDir ${location}`);
  const installedLock = optionalFile(path.join(location, 'lock.yaml'), readYaml);
  if (lock && installedLock !== undefined && !isDeepStrictEqual(lock, installedLock)) {
    report('WARN', 'pnpm virtual store lock differs from pnpm-lock.yaml.');
  }
}

function browserReactVersions(root, anchor, semver) {
  const fromDsh = createRequire(anchor);
  const entry = containedPath(root, fromDsh.resolve('@deepseek-ai/dsh-web-frontend/dist/index.html'));
  const dist = path.dirname(entry);
  const html = fs.readFileSync(entry, 'utf8');
  const scripts = [...html.matchAll(/(?:src|href)=["'](\.\/assets\/[^"']+\.js)["']/g)].map(match => match[1]);
  const assets = scripts.map(file => fs.readFileSync(containedPath(dist, path.resolve(dist, file)), 'utf8')).join('\n');
  // Read the generated browser module table and bundled version markers as data.
  // React in this table is shared with web plugins even when npm cannot resolve it.
  if (!/\{[^{}]{0,512}\breact\s*:\s*[\w$]+\s*,\s*["']react\/jsx-runtime["']\s*:/.test(assets)) {
    throw new Error('the shared React module table was not found in the DSH Web frontend');
  }
  const versions = new Map();
  const react = assets.match(/([\w$]+)\.useTransition\s*=[\s\S]{0,220}?\1\.version\s*=\s*["']([^"']+)["']/)?.[2];
  const dom = assets.match(/\bversion\s*:\s*["']([^"']+)["']\s*,\s*rendererPackageName\s*:\s*["']react-dom["']/)?.[1];
  if (semver.valid(react)) versions.set('react', react);
  if (semver.valid(dom) && /["']react-dom\/client["']\s*:/.test(assets)) versions.set('react-dom', dom);
  return versions;
}

function packagePeer(name, from, modules, root, supplied, semver) {
  const paths = createRequire(from).resolve.paths(name) ?? [];
  const probe = base => optionalFile(path.join(base, name, 'package.json'), () => readInstalled(name, path.join(base, name), root, semver));
  for (const base of paths.filter(base => isWithin(modules, base))) {
    const peer = probe(base);
    if (peer) return peer.pkg.version;
  }
  if (supplied.has(name)) return readInstalled(name, supplied.get(name), root, semver).pkg.version;
  for (const base of paths.filter(base => isWithin(root, base) && !isWithin(modules, base))) {
    const peer = probe(base);
    if (peer) return peer.pkg.version;
  }
}

function hasUnreferencedReactPeer(pkg, file) {
  // A bundle can retain a React peer after removing its web client. A
  // self-contained Host entry gives us evidence to report that declaration
  // without treating the browser copy as a Node provider.
  if (!pkg.dsh?.bundle || pkg.dsh.client || typeof pkg.main !== 'string') return false;
  try {
    const directory = path.dirname(file);
    const entry = fs.readFileSync(containedPath(directory, path.resolve(directory, pkg.main)), 'utf8');
    return !/\b(?:import|require)\s*\(|["'`]\.{1,2}\/|["'`]react(?:-dom)?["'`/]/.test(entry);
  } catch {
    return false;
  }
}

function checkPackagePeers(installed, modules, context, supplied, report) {
  const { pkg, file, exemption } = installed;
  const { semver, root } = context;
  if (pkg.peerDependencies === undefined) return;
  if (!isRecord(pkg.peerDependencies)) throw new Error(`${pkg.name} declares an invalid peerDependencies object.`);
  for (const [name, range] of Object.entries(pkg.peerDependencies)) {
    if (!packageName.test(name) || typeof range !== 'string' || !range.trim()) {
      report('FAIL', `${pkg.name} declares an invalid peer requirement for ${name}.`);
      continue;
    }
    const optional = pkg.peerDependenciesMeta?.[name]?.optional === true;
    const level = optional || (exemption && isDshPeer(name)) ? 'WARN' : 'FAIL';
    try {
      const reactPeer = name === 'react' || name === 'react-dom';
      const browser = reactPeer && pkg.dsh?.client?.platform === 'web';
      const shared = browser ? context.browserReact() : undefined;
      const actual = browser ? shared.versions?.get(name) : packagePeer(name, file, modules, root, supplied, semver);
      if (browser && !actual) {
        if (!optional) report('WARN', `${pkg.name} requires ${name}@${range}. Could not identify the shared browser version${shared.error ? ` (${shared.error})` : ''}.`);
        continue;
      }
      if (!actual) {
        if (!optional) {
          if (reactPeer && hasUnreferencedReactPeer(pkg, file)) {
            report('WARN', `${pkg.name} declares ${name}@${range} without a web client or a reference in its Host entry.`);
          } else {
            report('FAIL', `${pkg.name} is missing peer ${name}@${range}.`);
          }
        }
        continue;
      }
      const expected = isDshPeer(name) && ['workspace:^', 'workspace:~', 'workspace:*'].includes(range) ? context.version : range;
      if (!semver.satisfies(actual, expected, { includePrerelease: isDshPeer(name) })) {
        report(level, `${pkg.name} requires peer ${name}@${range}, found ${actual}${browser ? ' in the shared browser module table' : ''}.`);
      }
    } catch (error) {
      report(level, `${pkg.name} could not verify peer ${name}@${range}: ${error.message}`);
    }
  }
}

async function inspectProfile(dir, context, report) {
  const { root, boot, anchor, version, semver } = context;
  const modules = path.join(dir, 'node_modules');
  const manifest = readJson(containedPath(dir, path.join(dir, 'package.json')));
  if (!isRecord(manifest)) throw new Error('Invalid Profile package.json.');
  const declarations = new Map();
  for (const field of dependencyFields) {
    if (manifest[field] === undefined) continue;
    if (!isRecord(manifest[field])) throw new Error(`Invalid Profile ${field}.`);
    for (const [name, spec] of Object.entries(manifest[field])) {
      if (!packageName.test(name) || typeof spec !== 'string' || !spec.trim()) throw new Error(`Invalid Profile dependency ${name}.`);
      declarations.set(name, { spec, field });
    }
  }
  const bundles = manifest.dsh?.profile?.bundles ?? [];
  if (!Array.isArray(bundles) || bundles.some(name => typeof name !== 'string' || !packageName.test(name))) {
    throw new Error('Invalid Profile bundle list.');
  }
  const attempt = (level, label, check) => {
    try { return check(); } catch (error) { report(level, `${label}: ${error.message.split(/\r?\n/, 1)[0]}`); }
  };
  const lock = attempt('FAIL', 'Profile lockfile', () => checkProfileLock(dir, manifest, declarations.size > 0, context, report));
  attempt('WARN', 'pnpm metadata', () => checkPnpmPaths(root, dir, declarations.size > 0, lock, context.readYaml, report));
  const exemptions = boot.readProfileVersionExemptions(dir);
  const installed = new Map();
  const check = (name, directory, boundary) => {
    const item = readInstalled(name, directory, boundary, semver);
    const issue = boot.evaluatePluginCompatibility(item.pkg, exemptions, version);
    if (issue) report(issue.exempted ? 'WARN' : 'FAIL', boot.pluginCompatibilityWarning(issue));
    item.exemption = issue?.exempted;
    installed.set(item.file, item);
    return item;
  };
  for (const [name, { spec, field }] of declarations) {
    attempt('FAIL', `Installed dependency ${name}`, () => {
      const directory = path.join(modules, name);
      if (field === 'optionalDependencies' && optionalFile(directory, () => true) === undefined) return;
      const alias = spec.startsWith('npm:') ? spec.slice(4).match(namedRef) : undefined;
      const { pkg } = check(alias?.[1] ?? name, directory, modules);
      const wanted = alias?.[2] ?? spec;
      const range = semver.validRange(wanted);
      if (range && (semver.valid(wanted) ? pkg.version !== wanted : !semver.satisfies(pkg.version, range, { includePrerelease: true }))) {
        throw new Error(`expected ${wanted}, found ${pkg.version}.`);
      }
      const ref = lock?.importers['.'][field]?.[name]?.version;
      const lockedVersion = ref && lockRef(name, ref).version;
      if (semver.valid(lockedVersion) && pkg.version !== lockedVersion) throw new Error(`lockfile expects ${lockedVersion}, found ${pkg.version}.`);
      report('OK', `Installed ${name}@${pkg.version}`);
    });
  }
  const layers = [];
  const skippedBundles = [];
  for (const name of new Set(bundles)) {
    if (context.retiredBundles.has(name)) {
      report('INFO', `DSH has retired bundle ${name}.`);
      continue;
    }
    const layer = attempt('FAIL', `Selected bundle ${name}`, () => {
      const directory = boot.resolveBundleDir('dsh', name, anchor, dir);
      const file = containedPath(root, path.join(directory, 'package.json'));
      const { pkg } = installed.get(file) ?? check(name, directory, root);
      if (!isRecord(pkg.dsh?.bundle)) throw new Error('missing dsh.bundle declaration.');
      boot.assertBundlePlatform(pkg.dsh.bundle.platforms, process.platform);
      const patchPaths = boot.bundlePatchPaths(directory, pkg.dsh.bundle);
      const realDirectory = containedPath(root, directory);
      if (!patchPaths.length) throw new Error('missing bundle patch list.');
      for (const patch of patchPaths) boot.loadOverlayPatches('dsh', containedPath(realDirectory, patch));
      report('OK', `Selected bundle ${name}`);
      return { packageName: name, packageDir: directory };
    });
    if (layer) layers.push(layer);
    else skippedBundles.push({ packageName: name });
  }
  if (installed.size === 0) return;
  const resolution = await boot.createRuntimeResolution({ installAnchor: anchor, home: path.join(root, 'data'),
    profile: { dir, layers, skippedBundles } });
  const supplied = new Map(resolution.entries.map(({ name, packageDir }) => [name, packageDir]));
  for (const item of installed.values()) checkPackagePeers(item, modules, context, supplied, report);
}

async function checkWebStartup(root, emit = console.log) {
  root = fs.realpathSync(root);
  const data = path.join(root, 'data');
  const profile = path.join(data, 'profiles', 'web');
  const config = (label, state, file, note) => emit(`[CONFIG] ${label} | ${state} | ${file}${note ? ` (${note})` : ''}`);
  const report = (level, message) => emit(`[PNPM] ${level} | ${message}`);
  emit('DeepSeek Harness Portable');
  emit(`ROOT     = ${root}`);
  emit(`DSH_HOME = ${data}`);
  emit(`Node     = ${process.version}`);
  emit(`pnpm     = ${readJson(path.join(root, 'node_modules', 'pnpm', 'package.json')).version}`);

  const { boot, anchor } = await profileContext(root);
  const fromBoot = createRequire(containedPath(root, createRequire(anchor).resolve('@deepseek-ai/dsh-app-boot')));
  const yaml = require(containedPath(root, fromBoot.resolve('js-yaml')));
  const semver = require(containedPath(root, fromBoot.resolve('semver')));
  const readYaml = file => yaml.load(fs.readFileSync(containedPath(root, file), 'utf8')) ?? null;
  const checkConfig = (label, name, read, absent) => {
    const file = path.join(profile, name);
    try {
      const result = optionalFile(file, () => read(containedPath(root, file)));
      config(label, result === undefined ? 'INFO' : 'OK', file, result === undefined ? absent : undefined);
      return result;
    } catch (error) {
      config(label, 'FAIL', file, error.message.split(/\r?\n/, 1)[0]);
      throw new Error(`Fix the Web Profile ${name} before starting DSH.`);
    }
  };
  checkConfig('Web Profile patch', 'cordis.patch.yml', file => boot.loadOverlayPatches('dsh', file), 'No local override');
  const manifest = checkConfig('Web Profile manifest', 'package.json', file => {
    const pkg = boot.readProfileManifest('dsh', path.dirname(file));
    for (const field of dependencyFields) {
      if (pkg[field] !== undefined && !isRecord(pkg[field])) throw new Error(`Invalid ${field}.`);
    }
    return pkg;
  }, 'Using the built-in Web Profile');
  checkConfig('Web Profile workspace', 'pnpm-workspace.yaml', file => {
    const settings = readYaml(file);
    if (!isRecord(settings)) throw new Error('Expected a YAML mapping.');
    return settings;
  }, 'No local pnpm settings');
  if (!manifest) {
    report('INFO', 'The built-in Web Profile has no local lockfile or pnpm store metadata.');
    return;
  }
  const hasDependencies = dependencyFields.some(field => Object.keys(manifest[field] ?? {}).length > 0);
  let lock;
  try {
    lock = checkProfileLock(profile, manifest, hasDependencies, { readYaml, semver }, report);
  } catch (error) {
    report('WARN', error.message.split(/\r?\n/, 1)[0]);
  }
  try {
    checkPnpmPaths(root, profile, hasDependencies, lock, readYaml, report);
  } catch (error) {
    report('WARN', error.message.split(/\r?\n/, 1)[0]);
  }
}

async function doctorProfiles(root, emit = console.log) {
  root = fs.realpathSync(root);
  const dir = path.join(root, 'data', 'profiles');
  const entries = optionalFile(dir, directory => fs.readdirSync(containedPath(root, directory), { withFileTypes: true })) ?? [];
  const profiles = entries.filter(entry => !entry.name.startsWith('.') && (entry.isDirectory() || entry.isSymbolicLink()))
    .map(entry => path.join(dir, entry.name))
    .filter(directory => fs.lstatSync(path.join(directory, 'package.json'), { throwIfNoEntry: false }))
    .sort();
  if (!profiles.length) {
    emit('[OK] No Profile package manifests found.');
    return 0;
  }
  const { boot, anchor, version } = await profileContext(root);
  const fromBoot = createRequire(containedPath(root, createRequire(anchor).resolve('@deepseek-ai/dsh-app-boot')));
  const semver = require(containedPath(root, fromBoot.resolve('semver')));
  const yaml = require(containedPath(root, fromBoot.resolve('js-yaml')));
  const official = await import(pathToFileURL(containedPath(root, fromBoot.resolve('@deepseek-ai/dsh-official-bundles'))));
  let browserVersions;
  const context = {
    root, boot, anchor, version, semver, retiredBundles: official.RETIRED_BUNDLES,
    readYaml: file => yaml.load(fs.readFileSync(containedPath(root, file), 'utf8')) ?? null,
    browserReact() {
      if (!browserVersions) {
        try {
          browserVersions = { versions: browserReactVersions(root, anchor, semver) };
        } catch (error) {
          browserVersions = { error: error.message };
        }
      }
      return browserVersions;
    },
  };
  let exitCode = 0;
  for (const directory of profiles) {
    const report = (level, message) => {
      emit(`[${level}] Profile ${path.basename(directory)}: ${message}`);
      if (level === 'FAIL') exitCode = 1;
    };
    try {
      await inspectProfile(containedPath(dir, directory), context, report);
    } catch (error) {
      report('FAIL', error.message);
    }
  }
  return exitCode;
}

async function main() {
  const [command, root, directory, destination] = process.argv.slice(2);
  switch (command) {
    case 'verify-lock': return verifyLock(root);
    case 'verify-native': return verifyNative(root);
    case 'verify-profile': return verifyProfile(root, directory, destination);
    case 'check-profile-compatibility': return checkInstalledProfiles(root, directory);
    case 'check-web-startup': return checkWebStartup(root);
    case 'doctor-profile': process.exitCode = await doctorProfiles(root); return;
    default: throw new Error(`Unknown manifest operation: ${command}`);
  }
}

module.exports = { checkWebStartup, doctorProfiles };

if (require.main === module) {
  main().catch(error => {
    console.error(`Portable: ${error.message}`);
    process.exitCode = 1;
  });
}
