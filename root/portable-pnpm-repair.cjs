const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { spawnSync } = require('node:child_process');
const { readProfile, checkProfile } = require('./portable-locks.cjs');
const text = require('./portable-i18n.cjs');
const { readJson } = require('./portable-utf8.cjs');

const lockName = 'pnpm-lock.yaml';
const manifestNames = ['package.json', lockName, 'pnpm-workspace.yaml'];
const dependencyFields = ['dependencies', 'optionalDependencies', 'devDependencies'];

function statLocal(file) {
  const stat = fs.lstatSync(file, { throwIfNoEntry: false });
  if (stat?.isSymbolicLink()) throw new Error(text('Replace the linked path with a local path before repair: {file}', { file }));
  return stat;
}

function backupLock(root, profile, requested) {
  if (requested) {
    const file = path.resolve(requested, lockName);
    if (!readProfile(profile, file).lock) throw new Error(text('No matching {lockName} in the specified backup.', { lockName }));
    return file;
  }
  // pnpm's virtual-store snapshot reflects the installed tree itself. Prefer it
  // when it matches the current manifest: its resolved versions are the ones
  // already on disk, unlike an older upgrade backup.
  const virtualStoreDir = checkProfile(profile).virtualStoreDir;
  if (virtualStoreDir) {
    const virtualLock = path.join(virtualStoreDir, 'lock.yaml');
    if (fs.lstatSync(virtualLock, { throwIfNoEntry: false })?.isFile() && readProfile(profile, virtualLock).lock) {
      return virtualLock;
    }
  }
  const backup = path.join(root, 'backup');
  const list = dir => fs.existsSync(dir) ? fs.readdirSync(dir, { withFileTypes: true }) : [];
  const repairs = path.join(backup, 'pnpm-store-repair');
  const candidates = [];
  for (const entry of list(repairs)) {
    if (entry.isDirectory()) candidates.push(path.join(repairs, entry.name, lockName));
  }
  for (const entry of list(backup)) {
    if (entry.isDirectory() && entry.name.startsWith('upgrade-')) candidates.push(path.join(backup, entry.name, 'profile', lockName));
  }
  const recent = candidates.map(file => ({ file, stat: fs.lstatSync(file, { throwIfNoEntry: false }) }))
    .filter(entry => entry.stat?.isFile())
    .sort((a, b) => b.stat.mtimeMs - a.stat.mtimeMs);
  return recent.find(({ file }) => readProfile(profile, file).lock)?.file;
}

function gitDependencyNames(manifest) {
  const specs = Object.entries({ ...manifest.dependencies, ...manifest.devDependencies, ...manifest.optionalDependencies });
  return specs.filter(([, spec]) => /^(?:github:|gitlab:|bitbucket:|git[+:@]|ssh:)|^https?:\/\/[^\s]+\.git(?:#|$)|^[\w.-]+\/[\w.-]+(?:#|$)/i.test(spec)).map(([name]) => name);
}

function installedDirectVersions(profile) {
  const manifest = readProfile(profile).manifest;
  const versions = {};
  for (const field of dependencyFields) {
    for (const name of Object.keys(manifest[field] || {}).sort()) {
      const file = path.join(profile, 'node_modules', ...name.split('/'), 'package.json');
      const stat = statLocal(file);
      if (!stat?.isFile()) continue;
      versions[name] = readJson(file).version;
    }
  }
  return versions;
}

function declaredDirectNames(profile) {
  const manifest = readProfile(profile).manifest;
  const names = [];
  for (const field of dependencyFields) {
    for (const name of Object.keys(manifest[field] || {})) {
      if (!names.includes(name)) names.push(name);
    }
  }
  return names;
}

function runPortablePnpm(root, profile, args, logFile) {
  let pnpmBin = path.join(root, 'node_modules', 'pnpm', 'bin', 'pnpm.cjs');
  if (!fs.existsSync(pnpmBin)) {
    const manifest = readJson(path.join(root, 'node_modules', 'pnpm', 'package.json'));
    const bin = typeof manifest.bin === 'string' ? manifest.bin : manifest.bin?.pnpm;
    if (typeof bin === 'string') pnpmBin = path.resolve(root, 'node_modules', 'pnpm', bin);
  }
  if (!fs.existsSync(pnpmBin)) throw new Error(text('Portable pnpm is unavailable: {file}', { file: pnpmBin }));
  const result = spawnSync(process.execPath, [pnpmBin, ...args], {
    cwd: profile, env: { ...process.env, CI: 'true' }, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, windowsHide: true,
  });
  if (logFile) {
    fs.appendFileSync(logFile, `$ pnpm ${args.join(' ')}\n${result.stdout || ''}${result.stderr || ''}\n`, { mode: 0o600 });
  }
  if (result.stdout) process.stdout.write(result.stdout);
  if (result.stderr) process.stderr.write(result.stderr);
  if (result.error && result.status === null) throw result.error;
  return { exitCode: result.status ?? 1, signal: result.signal };
}

async function reconcileLock(root, profile) {
  const { withFileLock, writeFileAtomic } = await import('@deepseek-ai/dsh-atomic-write');
  const liveLock = path.join(profile, lockName);
  const backupRoot = path.join(root, 'backup', 'pnpm-lock-repair');
  for (const dir of [path.join(root, 'data'), path.dirname(profile), profile, path.dirname(backupRoot), backupRoot]) statLocal(dir);
  await withFileLock(path.join(profile, 'package.json'), async () => {
    for (const name of manifestNames) statLocal(path.join(profile, name));
    const current = readProfile(profile);
    if (current.lock) return;
    const beforeInstalled = installedDirectVersions(profile);
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    const backup = path.join(backupRoot, `${stamp}-${randomUUID().slice(0, 8)}`);
    fs.mkdirSync(backup, { recursive: true });
    const saved = new Map();
    for (const name of manifestNames) {
      const file = path.join(profile, name);
      if (!fs.existsSync(file)) continue;
      const bytes = fs.readFileSync(file);
      fs.writeFileSync(path.join(backup, name), bytes);
      saved.set(name, bytes);
    }
    console.log(`[PNPM] ${text('Profile lock repair backup: {backup}', { backup })}`);
    if (!current.lock) fs.rmSync(liveLock, { force: true });
    const logFile = path.join(backup, 'pnpm.log');
    try {
      // Use the installed tree to resolve only the missing or inconsistent lock data.
      // --lockfile-only leaves node_modules untouched and preserves already-installed versions.
      // Run pnpm directly: DSH's compatibility wrapper rejects older installed plugins
      // after the lock-only operation, before the updater has a chance to replace them.
      const result = runPortablePnpm(root, profile, [
        'install', '--lockfile-only', '--no-frozen-lockfile', '--ignore-scripts', '--prefer-offline', '--reporter=append-only',
        '--config.minimum-release-age-strict=true', '--config.strict-dep-builds=false',
      ], logFile);
      if (result.exitCode !== 0) {
        throw new Error(text('pnpm could not rebuild the lockfile (exit {code}). Diagnostics: {log}', { code: result.exitCode, log: logFile }));
      }
      const after = readProfile(profile);
      const state = checkProfile(profile);
      const packageFile = path.join(profile, 'package.json');
      if (!after.lock || !state.lockUsable || !saved.has('package.json') || !fs.readFileSync(packageFile).equals(saved.get('package.json'))) {
        throw new Error(text('The rebuilt pnpm lockfile failed profile verification.'));
      }
      const afterInstalled = installedDirectVersions(profile);
      if (JSON.stringify(beforeInstalled) !== JSON.stringify(afterInstalled)) {
        throw new Error(text('The lockfile rebuild unexpectedly changed installed dependencies.'));
      }
      for (const name of Object.keys(beforeInstalled)) {
        if (state.missing.some(entry => entry.startsWith(`${name} (`))) {
          throw new Error(text('The rebuilt lockfile would change the installed version of {name}.', { name }));
        }
      }
      const allDeclaredInstalled = declaredDirectNames(profile).every(name =>
        Object.prototype.hasOwnProperty.call(beforeInstalled, name));
      if (state.missing.length === 0 && allDeclaredInstalled) {
        // A lockfile-only operation does not refresh pnpm's virtual-store snapshot.
        // A frozen install is a metadata-only no-op when every package is already
        // present, and keeps node_modules consistent with the rebuilt lockfile.
        const sync = runPortablePnpm(root, profile, [
          'install', '--frozen-lockfile', '--ignore-scripts', '--prefer-offline', '--reporter=append-only',
          '--config.minimum-release-age-strict=true', '--config.strict-dep-builds=false',
        ], logFile);
        if (sync.exitCode !== 0) {
          throw new Error(text('pnpm could not sync the virtual store with the rebuilt lockfile (exit {code}). Diagnostics: {log}', { code: sync.exitCode, log: logFile }));
        }
        const synced = checkProfile(profile);
        if (!synced.lockUsable || synced.missing.length !== 0 ||
            JSON.stringify(installedDirectVersions(profile)) !== JSON.stringify(beforeInstalled)) {
          throw new Error(text('The rebuilt pnpm lockfile failed final installation verification.'));
        }
      }
      console.log(`[PNPM] ${text('Rebuilt pnpm-lock.yaml from the installed Web Profile dependencies.', { backup })}`);
    } catch (error) {
      for (const name of manifestNames) {
        const file = path.join(profile, name);
        if (saved.has(name)) await writeFileAtomic(file, saved.get(name), { mode: 0o600 });
        else fs.rmSync(file, { force: true });
      }
      console.error(`[PNPM] ${text('Restored the pre-repair Profile files after lockfile rebuild failed.')}`);
      throw error;
    }
  }, { waitMs: 120000 });
}

function assertGitAvailable(manifest) {
  const gitNames = gitDependencyNames(manifest);
  if (!gitNames.length) return;
  const probe = spawnSync('git.exe', ['--version'], { stdio: 'ignore', windowsHide: true, timeout: 5000 });
  if (probe.status !== 0) {
    const reason = probe.error?.code ?? probe.signal ?? text('exit {status}', { status: probe.status });
    throw new Error(text('Git is required to resolve these Web Profile dependencies: {names}. The recovery subprocess could not run git.exe --version ({reason}). Use -GitPath with a working Git installation, or restore a matching pnpm-lock.yaml. No package files were moved.', {
      names: gitNames.join(', '), reason,
    }));
  }
}

function applyCompatibilityPins(root, manifest, planFile) {
  if (!planFile) return { pins: [], changed: false };
  const plan = readJson(planFile);
  const core = readJson(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
  if (plan.targetVersion !== core.version || !Array.isArray(plan.pins)) {
    throw new Error(text('The Profile recovery plan does not match the installed DSH version. Run the updater again.'));
  }
  const fields = ['dependencies', 'devDependencies', 'optionalDependencies'];
  const names = new Set();
  let changed = false;
  for (const pin of plan.pins) {
    if (!pin || typeof pin.name !== 'string' || !/^(?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*$/i.test(pin.name) ||
        names.has(pin.name) || typeof pin.version !== 'string' || !/^\d+\.\d+\.\d+(?:-[0-9a-z.-]+)?(?:\+[0-9a-z.-]+)?$/i.test(pin.version) ||
        typeof pin.previous !== 'string' || !/^[a-z0-9.*~^<>=| +_-]+$/i.test(pin.previous)) {
      throw new Error(text('The Profile recovery plan has an invalid or duplicate registry pin.'));
    }
    names.add(pin.name);
    const groups = fields.map(field => manifest[field]).filter(group => group && Object.hasOwn(group, pin.name));
    if (!groups.length || groups.some(group => group[pin.name] !== pin.previous)) {
      throw new Error(text('The Profile requirement for {name} changed during planning. Run the updater again.', { name: pin.name }));
    }
    for (const group of groups) group[pin.name] = pin.version;
    changed ||= pin.previous !== pin.version;
  }
  return { pins: plan.pins, changed };
}

async function repair(root, profile, expectedStore, lockMode, sourceLock, planFile, expectedVirtualStore) {
  const { withFileLock, writeFileAtomic } = await import('@deepseek-ai/dsh-atomic-write');
  const modules = path.join(profile, 'node_modules');
  const liveLock = path.join(profile, lockName);
  const backupRoot = path.join(root, 'backup', 'pnpm-store-repair');
  for (const dir of [path.join(root, 'data'), path.dirname(profile), profile, path.dirname(backupRoot), backupRoot]) statLocal(dir);
  await withFileLock(path.join(profile, 'package.json'), async () => {
    for (const name of manifestNames) statLocal(path.join(profile, name));
    const current = readProfile(profile);
    const useSeedLock = lockMode === 'frozen';
    if (current.lockExists && !current.lock && !useSeedLock && !planFile) throw new Error(text('The current pnpm lockfile does not match package.json.'));
    if (current.lock && sourceLock && path.resolve(sourceLock) !== liveLock) {
      throw new Error(text('A current pnpm lockfile appeared during repair preparation. Run the repair again.'));
    }
    const wantedLock = sourceLock || liveLock;
    if (useSeedLock && !readProfile(profile, wantedLock).lock) throw new Error(text('No pnpm lockfile matches the current profile.'));
    if (!useSeedLock && current.lock) throw new Error(text('A current pnpm lockfile appeared during repair preparation. Run the repair again.'));
    const { pins, changed } = applyCompatibilityPins(root, current.manifest, planFile);
    const frozen = useSeedLock && !changed;
    if (!frozen) assertGitAvailable(current.manifest);
    const lockBytes = useSeedLock ? fs.readFileSync(wantedLock) : undefined;

    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    const backup = path.join(backupRoot, `${stamp}-${randomUUID().slice(0, 8)}`);
    fs.mkdirSync(backup, { recursive: true });
    const saved = new Map();
    for (const name of manifestNames) {
      const file = path.join(profile, name);
      if (fs.existsSync(file)) {
        const bytes = fs.readFileSync(file);
        fs.writeFileSync(path.join(backup, name), bytes);
        saved.set(name, bytes);
      }
    }
    const previousModules = path.join(backup, 'node_modules');
    const hadModules = Boolean(statLocal(modules));
    const logFile = path.join(backup, 'pnpm.log');
    console.log(`[PNPM] ${text('Recovery backup: {backup}', { backup })}`);
    // Rename on this volume before pnpm touches the install directory. Previous
    // package files remain intact even when a registry fetch or a build fails.
    if (hadModules) fs.renameSync(modules, previousModules);
    try {
      if (!useSeedLock && current.lockExists && !current.lock) fs.rmSync(liveLock, { force: true });
      if (lockBytes && !current.lock) await writeFileAtomic(liveLock, lockBytes, { mode: 0o600 });
      if (changed) {
        await writeFileAtomic(path.join(profile, 'package.json'), `${JSON.stringify(current.manifest, null, 2)}\n`, { mode: 0o600 });
      }
      if (pins.length) console.log(`[PNPM] ${text('Recovering with {count} exact compatible plugin versions for DSH.', { count: pins.length })}`);
      const install = runPortablePnpm(root, profile, [
        'install', frozen ? '--frozen-lockfile' : '--no-frozen-lockfile', '--prefer-offline', '--no-optimistic-repeat-install',
        '--config.minimum-release-age-strict=true', '--config.strict-dep-builds=false',
      ], logFile);
      if (install.exitCode !== 0) {
        throw new Error(text('pnpm install failed (exit {code}). Diagnostics: {log}', { code: install.exitCode, log: logFile }));
      }
      const state = checkProfile(profile);
      const sameStore = state.storeDir && path.relative(expectedStore, state.storeDir) === '';
      const sameVirtualStore = !expectedVirtualStore || (state.virtualStoreDir && path.relative(expectedVirtualStore, state.virtualStoreDir) === '');
      if (!sameStore || !sameVirtualStore || !state.lockUsable || state.missing.length) {
        const summary = text('Store, lockfile or packages failed verification.');
        throw new Error(state.missing.length ? `${summary} ${state.missing.join('; ')}` : summary);
      }
      if (frozen && !fs.readFileSync(liveLock).equals(lockBytes)) throw new Error(text('The frozen lockfile changed during installation.'));
      for (const { name, version } of pins) {
        const installed = readJson(path.join(modules, name, 'package.json'));
        if (installed.version !== version) {
          throw new Error(text('Recovery expected {name}@{expected}, found {actual}.', { name, expected: version, actual: installed.version }));
        }
      }
      console.log(`[PNPM] ${text('Store and Profile dependencies verified: {store}', { store: state.storeDir })}`);
      if (pins.length) console.log(`[PNPM] ${text('Verified all {count} selected plugin versions.', { count: pins.length })}`);
    } catch (error) {
      try {
        if (fs.lstatSync(modules, { throwIfNoEntry: false })) fs.renameSync(modules, path.join(backup, 'node_modules-incomplete'));
        if (hadModules) fs.renameSync(previousModules, modules);
        for (const name of manifestNames) {
          const file = path.join(profile, name);
          if (saved.has(name)) await writeFileAtomic(file, saved.get(name), { mode: 0o600 });
          else fs.rmSync(file, { force: true });
        }
        console.error(`[PNPM] ${text('Restored the pre-repair Profile files and installed dependency state.')}`);
      } catch (rollbackError) {
        throw new Error(text('{error} Recovery could not finish: {rollback}. Backup: {backup}', {
          error: error.message, rollback: rollbackError.message, backup,
        }));
      }
      throw error;
    }
  }, { waitMs: 120000 });
}

async function main() {
  const [mode, rootArg, arg1, arg2, arg3, planFile, expectedVirtualStore] = process.argv.slice(2);
  const root = path.resolve(rootArg);
  const profile = path.join(root, 'data', 'profiles', 'web');
  if (mode === 'find-lock') {
    const value = JSON.stringify({ file: backupLock(root, profile, arg1) ?? null });
    process.stdout.write(value.replace(/[^\x00-\x7f]/g, char =>
      `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`));
  } else if (mode === 'git-dependencies') {
    const names = gitDependencyNames(readProfile(profile).manifest);
    process.stdout.write(JSON.stringify({ names }).replace(/[^\x00-\x7f]/g, char =>
      `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`));
  } else if (mode === 'reconcile-lock') {
    await reconcileLock(root, profile);
  } else if (mode === 'repair') {
    if (arg2 !== 'frozen' && arg2 !== 'unlocked') throw new Error(text('Unknown repair mode.'));
    await repair(root, profile, arg1, arg2, arg3 === '-' ? undefined : arg3,
      planFile === '-' ? undefined : planFile, expectedVirtualStore);
  } else {
    throw new Error(text('Unknown pnpm recovery operation.'));
  }
}

module.exports = { reconcileLock, repair, backupLock, gitDependencyNames };

if (require.main === module) {
  main().catch(error => {
    console.error(`[PNPM] ${error.message}`);
    process.exitCode = 1;
  });
}
