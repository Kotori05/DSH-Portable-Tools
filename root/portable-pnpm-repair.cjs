const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { spawnSync } = require('node:child_process');
const { readProfile, checkProfile } = require('./portable-locks.cjs');
const text = require('./portable-i18n.cjs');
const { readJson } = require('./portable-utf8.cjs');

const lockName = 'pnpm-lock.yaml';
const manifestNames = ['package.json', lockName, 'pnpm-workspace.yaml'];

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
  const { runProfilePnpm } = await import('@deepseek-ai/dsh-plugin-manager/operations');
  const modules = path.join(profile, 'node_modules');
  const liveLock = path.join(profile, lockName);
  const backupRoot = path.join(root, 'backup', 'pnpm-store-repair');
  for (const dir of [path.join(root, 'data'), path.dirname(profile), profile, path.dirname(backupRoot), backupRoot]) statLocal(dir);
  await withFileLock(path.join(profile, 'package.json'), async () => {
    for (const name of manifestNames) statLocal(path.join(profile, name));
    const current = readProfile(profile);
    if (current.lockExists && !current.lock) throw new Error(text('The current pnpm lockfile does not match package.json.'));
    if (current.lock && sourceLock && path.resolve(sourceLock) !== liveLock) {
      throw new Error(text('A current pnpm lockfile appeared during repair preparation. Run the repair again.'));
    }
    const useSeedLock = lockMode === 'frozen';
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
    console.log(`[PNPM] ${text('Recovery backup: {backup}', { backup })}`);
    // Rename on this volume before pnpm touches the install directory. Previous
    // package files remain intact even when a registry fetch or a build fails.
    if (hadModules) fs.renameSync(modules, previousModules);
    try {
      if (lockBytes && !current.lock) await writeFileAtomic(liveLock, lockBytes, { mode: 0o600 });
      if (changed) {
        await writeFileAtomic(path.join(profile, 'package.json'), `${JSON.stringify(current.manifest, null, 2)}\n`, { mode: 0o600 });
      }
      if (pins.length) console.log(`[PNPM] ${text('Recovering with {count} exact compatible plugin versions for DSH.', { count: pins.length })}`);
      const context = { profile: 'web', dir: profile, cwd: root, installAnchor: path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json') };
      const install = await runProfilePnpm(context, [
        'install', frozen ? '--frozen-lockfile' : '--no-frozen-lockfile', '--prefer-offline', '--no-optimistic-repeat-install',
      ], {
        execution: 'cli', outputBytes: 16384, activateNewBundles: false,
        onOutput: (text, stream) => process[stream].write(text),
      });
      if (install.exitCode !== 0) {
        throw new Error(text('pnpm install failed (exit {code}). Diagnostics: {log}', { code: install.exitCode, log: install.logPath }));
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
  } else if (mode === 'repair') {
    if (arg2 !== 'frozen' && arg2 !== 'unlocked') throw new Error(text('Unknown repair mode.'));
    await repair(root, profile, arg1, arg2, arg3 === '-' ? undefined : arg3,
      planFile === '-' ? undefined : planFile, expectedVirtualStore);
  } else {
    throw new Error(text('Unknown pnpm recovery operation.'));
  }
}

main().catch(error => {
  console.error(`[PNPM] ${error.message}`);
  process.exitCode = 1;
});
