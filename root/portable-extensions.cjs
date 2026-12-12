// The inventory contains declarations only. Deployment manifests also carry npm locks and explicitly selected skill files.
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { createRequire } = require('node:module');
const { isDeepStrictEqual } = require('node:util');
const { pathToFileURL } = require('node:url');
const { readJson } = require('./portable-utf8.cjs');

const inventory = 'portable-extensions.json';
const idPattern = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const npmName = /^(?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*$/;
const versionPattern = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;
const reserved = /^(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|$)/i;
const tarball = /^https:\/\/registry\.npmjs\.org\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+\/-\/[a-z0-9_.+-]+\.tgz$/i;
const integrity = /^(?:sha512|sha384|sha256|sha1)-[A-Za-z0-9+/]+={0,2}$/;
const fields = ['id', 'package', 'version', 'entry', 'platforms', 'skills', 'mcpServers', 'credentials'];
const platforms = ['win32', 'linux', 'win32-x64', 'win32-arm64', 'linux-x64', 'linux-arm64'];

function record(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function portablePath(value) {
  return typeof value === 'string' && value.length <= 240 && value.split('/').every(segment =>
    segment && !/[\\<>:"|?*\x00-\x1f]/.test(segment) && !/[ .]$/.test(segment) && !reserved.test(segment));
}

function uniqueStrings(values, valid) {
  return Array.isArray(values) && values.length <= 64 && values.every(value => typeof value === 'string' && valid(value)) &&
    new Set(values.map(value => value.toLowerCase())).size === values.length;
}

function validSkill(file) {
  return portablePath(file) && /^skills\/[^/]+\/[^/]/.test(file) &&
    file.split('/').every(segment => !segment.startsWith('.')) && /\.(?:md|txt|json|ya?ml)$/i.test(file);
}

function validate(extensions, bundled = false) {
  if (!Array.isArray(extensions) || extensions.length > 32) throw new Error('Invalid Portable extensions list.');
  const ids = new Set();
  const skillPaths = new Set();
  const servers = new Set();
  for (const item of extensions) {
    const allowed = bundled ? [...fields, 'lock', 'skillFiles'] : fields;
    if (!record(item) || Object.keys(item).some(key => !allowed.includes(key)) ||
        typeof item.id !== 'string' || !idPattern.test(item.id) || reserved.test(item.id) || ids.has(item.id) ||
        typeof item.package !== 'string' || !npmName.test(item.package) || !portablePath(item.package) ||
        typeof item.version !== 'string' || !versionPattern.test(item.version) ||
        !portablePath(item.entry) || !/\.(?:cjs|mjs|js)$/.test(item.entry) ||
        !uniqueStrings(item.platforms, value => platforms.includes(value)) || !item.platforms.length ||
        !uniqueStrings(item.skills, validSkill) || !uniqueStrings(item.mcpServers, value => /^[A-Za-z0-9_.-]{1,80}$/.test(value)) ||
        !uniqueStrings(item.credentials, value => /^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(value))) {
      throw new Error('Invalid or duplicate Portable extension declaration.');
    }
    ids.add(item.id);
    for (const file of item.skills) {
      const key = file.toLowerCase();
      if (skillPaths.has(key)) throw new Error('A skill file belongs to more than one Portable extension.');
      skillPaths.add(key);
    }
    for (const server of item.mcpServers) {
      if (servers.has(server)) throw new Error('An MCP server belongs to more than one Portable extension.');
      servers.add(server);
    }
    if (bundled) {
      if (typeof item.lock !== 'string') throw new Error('Expected an encoded npm lockfile.');
      packageForLock(item, JSON.parse(item.lock));
      if (!record(item.skillFiles) || Object.keys(item.skillFiles).length !== item.skills.length ||
          item.skills.some(file => !Object.hasOwn(item.skillFiles, file) || typeof item.skillFiles[file] !== 'string' ||
            Buffer.byteLength(item.skillFiles[file]) > 128 * 1024 || item.skillFiles[file].includes('\0'))) {
        throw new Error(`Invalid skill payload for extension ${item.id}.`);
      }
    }
  }
  return extensions;
}

function local(root, relative, optional = false) {
  if (!portablePath(relative)) throw new Error('Invalid Portable extension path.');
  let current = root;
  for (const component of relative.split('/')) {
    current = path.join(current, component);
    const info = fs.lstatSync(current, { throwIfNoEntry: false });
    if (!info && optional) return;
    if (!info || info.isSymbolicLink()) throw new Error(`Missing or linked path: ${relative}`);
  }
  return current;
}

function readLimited(file, maximum = 1024 * 1024) {
  const info = fs.lstatSync(file);
  if (!info.isFile() || info.isSymbolicLink() || info.size > maximum) throw new Error('Expected a local, bounded extension file.');
  return readJson(file);
}

function registered(root) {
  const file = local(root, inventory, true);
  if (!file) return [];
  const contents = readLimited(file);
  if (!record(contents) || Object.keys(contents).length !== 2 || contents.schemaVersion !== 1) {
    throw new Error('Expected Portable extensions inventory schema version 1.');
  }
  return validate(contents.extensions);
}

function packageForLock(item, lock) {
  const packages = lock?.packages;
  const top = packages?.[''];
  const deps = top?.dependencies;
  if (lock?.lockfileVersion !== 3 || !record(packages) || !record(top) || !record(deps) ||
      Object.keys(packages).length > 2000 || top.devDependencies || top.optionalDependencies || top.workspaces ||
      Object.keys(deps).length !== 1 || typeof deps[item.package] !== 'string' || !/^[~^<>=*| 0-9A-Za-z.+-]+$/.test(deps[item.package]) ||
      packages[`node_modules/${item.package}`]?.version !== item.version) {
    throw new Error(`Expected an npm v3 lock for ${item.package}@${item.version}, with one direct dependency.`);
  }
  for (const [location, pkg] of Object.entries(packages)) {
    if (!location) continue;
    const names = location.split('node_modules/').slice(1).map((name, index, all) => index < all.length - 1 ? name.slice(0, -1) : name);
    if (!portablePath(location) || !location.startsWith('node_modules/') || !names.every(name => npmName.test(name)) || !record(pkg) || pkg.link ||
        typeof pkg.version !== 'string' || !versionPattern.test(pkg.version) ||
        typeof pkg.resolved !== 'string' || !tarball.test(pkg.resolved) ||
        typeof pkg.integrity !== 'string' || !integrity.test(pkg.integrity)) {
      throw new Error(`Expected public integrity-pinned npm packages in the lock for ${item.id}.`);
    }
  }
  return { ...(top.name && npmName.test(top.name) ? { name: top.name } : {}),
    ...(top.version && versionPattern.test(top.version) ? { version: top.version } : {}), private: true, dependencies: deps };
}

function portableLock(item, lock) {
  const { dependencies, name, version } = packageForLock(item, lock);
  const packages = { '': { ...(name ? { name } : {}), ...(version ? { version } : {}), dependencies } };
  for (const [location, pkg] of Object.entries(lock.packages)) {
    if (!location) continue;
    const clean = {
      version: pkg.version, resolved: pkg.resolved, integrity: pkg.integrity,
    };
    for (const key of ['optional', 'dev', 'devOptional', 'peer', 'hasInstallScript']) {
      if (pkg[key] === true) clean[key] = true;
    }
    for (const key of ['os', 'cpu', 'libc']) {
      if (uniqueStrings(pkg[key], value => /^!?[a-z0-9_-]+$/.test(value))) clean[key] = pkg[key];
    }
    for (const key of ['dependencies', 'optionalDependencies', 'peerDependencies']) {
      if (!Object.hasOwn(pkg, key)) continue;
      if (!record(pkg[key]) || Object.entries(pkg[key]).some(([dependency, spec]) =>
        !npmName.test(dependency) || typeof spec !== 'string' || !/^[~^<>=*| 0-9A-Za-z.+-]{1,128}$/.test(spec))) {
        throw new Error(`Unsupported dependency source in the lock for ${item.id}.`);
      }
      clean[key] = pkg[key];
    }
    if (record(pkg.peerDependenciesMeta)) {
      const optional = Object.keys(clean.peerDependencies ?? {}).filter(name => pkg.peerDependenciesMeta[name]?.optional === true);
      if (optional.length) clean.peerDependenciesMeta = Object.fromEntries(optional.map(name => [name, { optional: true }]));
    }
    packages[location] = clean;
  }
  return { lockfileVersion: 3, packages };
}

function exportExtensions(root) {
  const extensions = registered(root).map(item => {
    const lock = portableLock(item, readLimited(local(root, `tools/${item.id}/package-lock.json`)));
    const skillFiles = Object.fromEntries(item.skills.map(file => {
      const target = local(root, file);
      const info = fs.lstatSync(target);
      if (!info.isFile() || info.size > 128 * 1024) throw new Error(`Expected a bounded skill file: ${file}`);
      return [file, new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(fs.readFileSync(target))];
    }));
    // Windows PowerShell 5.1 cannot deserialize the empty root key in an npm lock.
    return { ...item, lock: JSON.stringify(lock), skillFiles };
  });
  return validate(extensions, true);
}

function supported(item) {
  return item.platforms.includes(process.platform) || item.platforms.includes(`${process.platform}-${process.arch}`);
}

function npmCli() {
  const binaryDirectory = path.dirname(process.execPath);
  return process.platform === 'win32'
    ? path.join(binaryDirectory, 'node_modules', 'npm', 'bin', 'npm-cli.js')
    : path.join(binaryDirectory, '..', 'lib', 'node_modules', 'npm', 'bin', 'npm-cli.js');
}

function entryFor(root, item, directory = `tools/${item.id}`) {
  const packageDir = `${directory}/node_modules/${item.package}`;
  const pkg = readLimited(local(root, `${packageDir}/package.json`));
  if (pkg.name !== item.package || pkg.version !== item.version) throw new Error(`Expected ${item.package}@${item.version}.`);
  const range = pkg.engines?.node;
  if (range) {
    const semver = require(path.join(path.dirname(npmCli()), '..', 'node_modules', 'semver'));
    if (!semver.satisfies(process.version, range)) throw new Error(`${item.package} requires Node ${range}.`);
  }
  const relative = `${packageDir}/${item.entry}`;
  const entry = local(root, relative);
  if (!fs.lstatSync(entry).isFile()) throw new Error(`Missing startup file: ${relative}`);
  return entry;
}

function extensionIssue(root, item) {
  if (!supported(item)) return 'not supported on this platform';
  try {
    entryFor(root, item);
    for (const file of item.skills) {
      if (!fs.lstatSync(local(root, file)).isFile()) throw new Error(`Missing skill file: ${file}`);
    }
  } catch (error) {
    return error.code ? `could not verify extension files (${error.code})` : error.message;
  }
  return null;
}

function storedCredentials(root) {
  try {
    const file = local(root, 'data/.credentials.yaml', true);
    if (!file) return {};
    const info = fs.lstatSync(file);
    if (!info.isFile() || info.size > 4 * 1024 * 1024) return null;
    const fromCli = createRequire(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
    let yaml;
    try { yaml = fromCli('yaml'); }
    catch { yaml = createRequire(fromCli.resolve('@deepseek-ai/dsh-plugin-manager/operations'))('yaml'); }
    return yaml.parse(fs.readFileSync(file, 'utf8'), { maxAliasCount: 0 })?.keys ?? {};
  } catch { return null; }
}

function inspectExtensions(root) {
  const extensions = registered(root);
  const keys = extensions.some(item => item.credentials.length) ? storedCredentials(root) : {};
  for (const item of extensions) {
    const issue = extensionIssue(root, item);
    console.log(`[EXTENSIONS] ${item.id}: ${issue ?? 'files and Node compatibility verified'}`);
    for (const name of item.credentials) {
      const legacyFile = item.id === 'openalex' && item.package === '@cyanheads/openalex-mcp-server' && name === 'OPENALEX_API_KEY'
        ? local(root, 'config/openalex.key', true) : undefined;
      const present = (keys && Object.hasOwn(keys, name) && typeof keys[name] === 'string' && keys[name].trim()) ||
        process.env[name]?.trim() || (legacyFile && fs.lstatSync(legacyFile).isFile() && fs.statSync(legacyFile).size > 0);
      console.log(`[EXTENSIONS] ${item.id}: credential ${name} ${present ? 'present' : keys ? 'missing from the local store and environment' : 'status unavailable'}`);
    }
  }
  if (!extensions.some(item => item.id === 'openalex') && local(root, 'tools/openalex', true)) {
    console.log('[EXTENSIONS] Legacy OpenAlex files detected. Register the extension before exporting it.');
  }
}

function writeJson(file, value) {
  fs.writeFileSync(file, `${JSON.stringify(value, null, 2)}\n`, { flag: 'wx' });
}

function readManifest(file) {
  const manifest = readLimited(file);
  if (manifest?.schemaVersion === 1 && !Object.hasOwn(manifest, 'extensions')) return [];
  if (manifest?.schemaVersion !== 2) throw new Error('Expected a Portable deployment manifest with extensions.');
  return validate(manifest.extensions, true).map(item => ({ ...item, lock: portableLock(item, JSON.parse(item.lock)) }));
}

function installNpm(directory, item) {
  const env = { ...process.env };
  for (const key of Object.keys(env)) {
    if (/^(?:NODE_OPTIONS|NODE_PATH|NPM_TOKEN|NODE_AUTH_TOKEN|NPM_CONFIG_.*|PNPM_.*|COREPACK_.*)$/i.test(key) &&
        !/^NPM_CONFIG_(?:HTTPS_PROXY|HTTP_PROXY|PROXY|NOPROXY|FETCH_TIMEOUT|FETCH_RETRIES)$/i.test(key)) delete env[key];
  }
  const npmrc = path.join(directory, '.portable-npmrc');
  fs.writeFileSync(npmrc, '', { flag: 'wx' });
  const result = spawnSync(process.execPath, [npmCli(), 'ci', '--omit=dev', '--ignore-scripts', '--no-audit', '--no-fund',
    '--registry=https://registry.npmjs.org/', `--userconfig=${npmrc}`, `--globalconfig=${npmrc}-global`,
    `--cache=${path.join(path.dirname(directory), '.npm-cache')}`, '--fetch-retries=1'],
    { cwd: directory, env, stdio: 'ignore', timeout: 300000, windowsHide: true });
  fs.unlinkSync(npmrc);
  if (result.status !== 0) throw new Error(`npm ci failed for ${item.id} (${result.error?.code ?? result.status ?? result.signal ?? 'unknown'}).`);
}

function installOne(root, stage, item) {
  const relative = `tools/${item.id}`;
  const current = local(root, relative, true);
  const target = path.join(root, relative);
  const missingSkills = [];
  for (const file of item.skills) {
    const existing = local(root, file, true);
    if (!existing) missingSkills.push(file);
    else if (!fs.lstatSync(existing).isFile() || fs.readFileSync(existing, 'utf8') !== item.skillFiles[file]) {
      throw new Error(`An existing skill differs: ${file}`);
    }
  }
  const staged = path.join(root, stage, item.id);
  let needsInstall = true;
  if (current) {
    const lock = local(root, `${relative}/package-lock.json`, true);
    if (!lock || !isDeepStrictEqual(portableLock(item, readLimited(lock)), item.lock)) throw new Error(`Existing tool has a different lockfile: ${relative}`);
    if (!extensionIssue(root, { ...item, skills: [] })) needsInstall = false;
    if (needsInstall && fs.readdirSync(current).some(file => !['package.json', 'package-lock.json', 'node_modules'].includes(file))) {
      throw new Error(`Existing tool contains extra files: ${relative}`);
    }
  }
  if (needsInstall) {
    fs.mkdirSync(staged);
    writeJson(path.join(staged, 'package.json'), packageForLock(item, item.lock));
    writeJson(path.join(staged, 'package-lock.json'), item.lock);
    installNpm(staged, item);
    const entry = entryFor(root, item, `${stage}/${item.id}`);
    const check = spawnSync(process.execPath, ['--check', entry], { env: { ...process.env, NODE_OPTIONS: '', NODE_PATH: '' }, stdio: 'ignore' });
    if (check.status !== 0) throw new Error(`Node could not parse the startup file for ${item.id}.`);
  }
  const moved = [];
  const previous = path.join(root, stage, `${item.id}.previous`);
  let replaced = false;
  let saved = false;
  try {
    for (const file of missingSkills) {
      const output = path.join(root, file);
      fs.mkdirSync(path.dirname(output), { recursive: true });
      fs.writeFileSync(output, item.skillFiles[file], { flag: 'wx' });
      moved.push(output);
    }
    if (needsInstall) {
      fs.mkdirSync(path.join(root, 'tools'), { recursive: true });
      if (current) { fs.renameSync(current, previous); saved = true; }
      fs.renameSync(staged, target);
      replaced = true;
    }
    const issue = extensionIssue(root, item);
    if (issue) throw new Error(issue);
  } catch (error) {
    if (replaced) fs.renameSync(target, staged);
    if (saved) fs.renameSync(previous, target);
    for (const output of moved) fs.unlinkSync(output);
    throw error;
  }
  if (saved) fs.rmSync(previous, { recursive: true });
}

function installExtensions(root, manifestFile) {
  const extensions = readManifest(manifestFile);
  if (!extensions.length) return true;
  const entries = new Map(registered(root).map(item => [item.id, item]));
  for (const item of extensions) {
    const declaration = Object.fromEntries(fields.map(key => [key, item[key]]));
    if (entries.has(item.id) && !isDeepStrictEqual(entries.get(item.id), declaration)) {
      throw new Error(`Existing declaration differs for ${item.id}. Review the inventory before replacing it.`);
    }
    entries.set(item.id, declaration);
  }
  const updated = validate([...entries.values()]);
  const stage = path.basename(fs.mkdtempSync(path.join(root, '.dsh-extensions-')));
  let success = true;
  try {
    const nextInventory = path.join(root, stage, inventory);
    writeJson(nextInventory, { schemaVersion: 1, extensions: updated });
    fs.renameSync(nextInventory, path.join(root, inventory));
    for (const item of extensions) {
      if (!supported(item)) {
        console.log(`[EXTENSIONS] ${item.id}: skipped on this platform.`);
        continue;
      }
      try {
        installOne(root, stage, item);
        console.log(`[EXTENSIONS] ${item.id}: installed and verified.`);
      } catch (error) {
        success = false;
        console.error(`[EXTENSIONS] ${item.id}: ${error.code ? `file operation failed (${error.code})` : error.message}`);
      }
    }
  } finally {
    // Keep the staging tree if a rollback itself left an original installation there.
    if (!fs.readdirSync(path.join(root, stage)).some(name => name.endsWith('.previous'))) {
      fs.rmSync(path.join(root, stage), { recursive: true });
    } else console.error(`[EXTENSIONS] Previous files retained in ${stage}.`);
  }
  return success;
}

async function runLocal(id, args) {
  const root = path.dirname(__dirname);
  const item = registered(root).find(extension => extension.id === id);
  if (!item) throw new Error('The requested Portable extension is not registered.');
  const issue = extensionIssue(root, item);
  if (issue) throw new Error(`${id}: ${issue}`);
  // Preserve file-based authentication for installations migrated from older releases.
  if (id === 'openalex' && item.package === '@cyanheads/openalex-mcp-server' && !process.env.OPENALEX_API_KEY) {
    const key = local(root, 'config/openalex.key', true);
    if (key && fs.lstatSync(key).isFile()) process.env.OPENALEX_API_KEY = fs.readFileSync(key, 'utf8').replace(/^\uFEFF/, '').trim();
  }
  const entry = entryFor(root, item);
  process.chdir(root);
  process.argv = [process.execPath, entry, ...args];
  try { await import(pathToFileURL(entry)); }
  catch (error) { throw new Error(`Could not start ${id} (${error.code ?? error.name}).`); }
}

function registerOpenAlex(root) {
  const extensions = registered(root);
  if (extensions.some(item => item.id === 'openalex')) throw new Error('OpenAlex is already registered.');
  const lock = readLimited(local(root, 'tools/openalex/package-lock.json'));
  const name = '@cyanheads/openalex-mcp-server';
  const item = {
    id: 'openalex', package: name, version: lock.packages?.[`node_modules/${name}`]?.version,
    entry: 'dist/index.js', platforms: ['win32', 'linux'], skills: ['skills/openalex-guide/SKILL.md'],
    mcpServers: ['openalex', 'mcp-openalex'], credentials: ['OPENALEX_API_KEY'],
  };
  validate([...extensions, item]);
  portableLock(item, lock);
  for (const skill of item.skills) {
    if (!fs.lstatSync(local(root, skill)).isFile()) throw new Error(`Missing skill file: ${skill}`);
  }
  const temporary = fs.mkdtempSync(path.join(root, '.dsh-register-'));
  try {
    writeJson(path.join(temporary, inventory), { schemaVersion: 1, extensions: [...extensions, item] });
    fs.renameSync(path.join(temporary, inventory), path.join(root, inventory));
  } finally { fs.rmSync(temporary, { recursive: true }); }
  console.log(`[EXTENSIONS] Registered ${name}@${item.version}. Review the skill before sharing a deployment manifest.`);
}

async function main([mode, root, file, ...args]) {
  if (mode === 'register-openalex' && root) return registerOpenAlex(fs.realpathSync(root));
  if (mode === 'run-local') return runLocal(root, file === undefined ? [] : [file, ...args]);
  if (!root || !['doctor', 'install', 'validate'].includes(mode) || (mode === 'install' && !file)) {
    throw new Error('Usage: portable-extensions.cjs doctor <root> | install <root> <deployment.json> | validate <deployment.json> | run-local <id> [arguments]');
  }
  if (mode === 'validate') { readManifest(root); return; }
  const resolved = fs.realpathSync(root);
  if (mode === 'doctor') inspectExtensions(resolved);
  else if (!installExtensions(resolved, file)) process.exitCode = 2;
}

module.exports = { exportExtensions, extensionIssue, registered, registerOpenAlex };
if (require.main === module) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`[EXTENSIONS] ${error.code ? `file operation failed (${error.code})` : error.message}`);
    process.exitCode = 1;
  });
}
