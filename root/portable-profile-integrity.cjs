const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { decodeUtf8 } = require('./portable-utf8.cjs');
const { createRequire } = require('node:module');
const { pathToFileURL } = require('node:url');

const binName = 'portable-profile-integrity';
const patchName = 'cordis.patch.yml';
const patchPaths = {
  user: ['data', patchName],
  'user-dot': ['data', `.${patchName}`],
  web: ['data', 'profiles', 'web', patchName],
};
const scopes = Object.keys(patchPaths);
const validScope = scope => scopes.includes(scope);
const isMapping = value => value !== null && typeof value === 'object' && !Array.isArray(value);

function fileResult(scope, file, state, issue, location) {
  return { scope, path: file, state, ...(issue && { issue }), ...location };
}

function report(files, extra) {
  return { ok: !files.some(file => file.state === 'invalid'), files, ...extra };
}

class IntegrityError extends Error {
  constructor(issue) {
    super(issue);
    this.issue = issue;
  }
}

// Reject junctions/reparse targets under the portable root and non-regular files.
// The root itself may be accessed using a drive or link alias, so canonicalize it once.
function localStat(root, parts, wantDirectory = false) {
  let current = root;
  for (const [index, part] of parts.entries()) {
    current = path.join(current, part);
    const stat = fs.lstatSync(current, { throwIfNoEntry: false });
    if (!stat) return undefined;
    const directory = wantDirectory || index < parts.length - 1;
    if (directory ? !stat.isDirectory() : !stat.isFile()) throw new IntegrityError('UNSAFE_PATH');
    if (index === parts.length - 1) return stat;
  }
}

function localBytes(root, parts) {
  if (!localStat(root, parts)) return undefined;
  return fs.readFileSync(path.join(root, ...parts));
}

// Resolve through the target portable installation, irrespective of the working directory.
function runtimeTools(root) {
  const requireFromCli = createRequire(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
  let appBootPath;
  let appBoot;
  const getAppBootPath = () => appBootPath ??= requireFromCli.resolve('@deepseek-ai/dsh-app-boot');
  return {
    async boot() {
      try {
        const entry = getAppBootPath();
        const boot = await (appBoot ??= import(pathToFileURL(entry).href));
        if (typeof boot.loadOverlayPatches !== 'function') throw new Error();
        return boot;
      } catch {
        throw new IntegrityError('PARSER_UNAVAILABLE');
      }
    },
    workspaceYaml() {
      try {
        return requireFromCli('yaml');
      } catch {
        try {
          return createRequire(requireFromCli.resolve('@deepseek-ai/dsh-plugin-manager/operations'))('yaml');
        } catch {
          throw new IntegrityError('PARSER_UNAVAILABLE');
        }
      }
    },
    async atomic() {
      try {
        const entry = createRequire(getAppBootPath()).resolve('@deepseek-ai/dsh-atomic-write');
        const atomic = await import(pathToFileURL(entry).href);
        if (typeof atomic.writeFileAtomic !== 'function' || typeof atomic.withFileLock !== 'function') throw new Error();
        return atomic;
      } catch {
        throw new IntegrityError('PARSER_UNAVAILABLE');
      }
    },
  };
}

function textLocation(text, offset) {
  const lines = text.slice(0, offset).split(/\r\n|\r|\n/);
  return { line: lines.length, column: lines.at(-1).length + 1 };
}

// Frequent UTF-8-as-GBK signatures and literal replacement characters are advisory.
// Don't count Han, Kana, an isolated private-use glyph or other non-ASCII text as corruption.
const mojibake = /\uFFFD|锟斤拷|锘縲|浣犲ソ|涓\uE15F枃|涓\uE15E浗|閰嶇疆|杩欐槸|娴嬭瘯|鎻掍欢|姝ｅ湪|浜哄伐鏅鸿兘/;

function healthyResult(scope, file, text) {
  const match = mojibake.exec(text);
  if (match) return fileResult(scope, file, 'suspect', 'SUSPECT_MOJIBAKE', textLocation(text, match.index));
  return fileResult(scope, file, 'ok');
}

function parsePatch(boot, file, parserPath = file) {
  try {
    boot.loadOverlayPatches(binName, parserPath);
  } catch (error) {
    const message = typeof error.message === 'string' ? error.message : '';
    const parsePrefix = `${binName}: failed to parse overlay ${parserPath}: `;
    if (message.startsWith(parsePrefix)) {
      const position = /\((\d+):(\d+)\)\s*$/.exec(message.slice(parsePrefix.length).split(/\r?\n/, 1)[0]);
      return { issue: 'YAML_SYNTAX', ...(position && { line: Number(position[1]), column: Number(position[2]) }) };
    }
    const issue = message.startsWith(`${binName}: failed to read overlay ${parserPath}: `) ? 'READ_FAILED' : 'PATCH_SHAPE';
    return { issue };
  }
}

function parseJson(file, text, bytes) {
  // App boot calls JSON.parse on the profile manifest without stripping a BOM.
  if (bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) return { issue: 'JSON_BOM', line: 1, column: 1 };
  try {
    const manifest = JSON.parse(text);
    if (!isMapping(manifest)) return { issue: 'JSON_SHAPE' };
    const bundles = manifest.dsh?.profile?.bundles;
    if (bundles != null && (!Array.isArray(bundles) || bundles.some(name => typeof name !== 'string'))) {
      return { issue: 'JSON_SHAPE' };
    }
  } catch (error) {
    const position = / at position (\d+)(?: \(line \d+ column \d+\))?$/u.exec(error.message);
    return { issue: 'JSON_SYNTAX', ...(position && textLocation(text, Number(position[1]))) };
  }
}

function parseWorkspace(yaml, text) {
  const lineCounter = new yaml.LineCounter();
  const document = yaml.parseDocument(text, { lineCounter });
  if (document.errors.length) {
    const diagnostic = document.errors[0];
    const position = diagnostic.linePos?.[0];
    return { issue: 'YAML_SYNTAX', ...(position && { line: position.line, column: position.col }) };
  }
  try {
    const value = document.toJS();
    if (value !== null && !isMapping(value)) return { issue: 'WORKSPACE_SHAPE' };
    if (value?.packages !== undefined && (!Array.isArray(value.packages) || value.packages.some(item => typeof item !== 'string'))) {
      return { issue: 'WORKSPACE_SHAPE' };
    }
  } catch {
    return { issue: 'YAML_SYNTAX' };
  }
}

async function inspectBytes(scope, file, bytes, parser) {
  try {
    const text = decodeUtf8(bytes);
    const diagnostic = await parser(text);
    if (diagnostic) {
      const { issue, ...location } = diagnostic;
      return fileResult(scope, file, 'invalid', issue, location);
    }
    return healthyResult(scope, file, text);
  } catch (error) {
    const issue = error.code === 'INVALID_UTF8' ? error.code : error.issue ?? 'READ_FAILED';
    return fileResult(scope, file, 'invalid', issue);
  }
}

async function checkPatch(root, tools, parts, captured) {
  const boot = await tools.boot();
  const result = parsePatch(boot, path.join(root, ...parts));
  if (!localBytes(root, parts)?.equals(captured)) return { issue: 'FILE_CHANGED' };
  return result;
}

async function check(root, tools) {
  const inputs = [
    ...scopes.map(scope => ({ scope, parts: patchPaths[scope], type: 'patch' })),
    { scope: 'profile-manifest', parts: ['data', 'profiles', 'web', 'package.json'], type: 'json' },
    { scope: 'profile-workspace', parts: ['data', 'profiles', 'web', 'pnpm-workspace.yaml'], type: 'workspace' },
  ];
  // DSH's CLI regenerates the generated Web cordis.yml before mounting it.
  const files = [];
  for (const { scope, parts, type } of inputs) {
    const file = path.join(root, ...parts);
    try {
      const bytes = localBytes(root, parts);
      if (!bytes) {
        files.push(fileResult(scope, file, 'missing'));
        continue;
      }
      files.push(await inspectBytes(scope, file, bytes, async text => {
        if (type === 'patch') return checkPatch(root, tools, parts, bytes);
        if (type === 'json') return parseJson(file, text, bytes);
        return parseWorkspace(tools.workspaceYaml(), text);
      }));
    } catch (error) {
      files.push(fileResult(scope, file, 'invalid', error.issue ?? 'READ_FAILED'));
    }
  }
  return report(files);
}

function newSnapshot(root) {
  const parentParts = ['backup', 'profile-integrity'];
  const parent = path.join(root, ...parentParts);
  localStat(root, parentParts, true);
  fs.mkdirSync(parent, { recursive: true, mode: 0o700 });
  const stamp = new Date().toISOString().replace(/[^\d]/g, '');
  return fs.mkdtempSync(path.join(parent, `${stamp}-`));
}

function saveSnapshot(snapshot, scope, bytes) {
  const folder = path.join(snapshot, scope);
  fs.mkdirSync(folder, { mode: 0o700 });
  const file = path.join(folder, patchPaths[scope].at(-1));
  const pending = `${file}.pending`;
  fs.writeFileSync(pending, bytes, { flag: 'wx', mode: 0o600 });
  fs.renameSync(pending, file);
  return file;
}

function backup(root) {
  const files = [];
  let snapshot;
  for (const scope of scopes) {
    const parts = patchPaths[scope];
    const file = path.join(root, ...parts);
    let bytes;
    try {
      bytes = localBytes(root, parts);
    } catch (error) {
      files.push(fileResult(scope, file, 'invalid', error.issue ?? 'READ_FAILED'));
      continue;
    }
    if (!bytes) {
      files.push(fileResult(scope, file, 'missing'));
      continue;
    }
    try {
      snapshot ??= newSnapshot(root);
      files.push(fileResult(scope, saveSnapshot(snapshot, scope, bytes), 'ok'));
    } catch (error) {
      files.push(fileResult(scope, file, 'invalid', error.issue ?? 'WRITE_FAILED'));
    }
  }
  return report(files);
}

function immediateDirectories(root, parts) {
  if (!localStat(root, parts, true)) return [];
  return fs.readdirSync(path.join(root, ...parts), { withFileTypes: true })
    .filter(entry => entry.isDirectory()).map(entry => entry.name);
}

async function list(root, tools, chosenScope) {
  const candidates = [];
  const history = ['backup', 'profile-integrity'];
  const upgrade = ['backup'];
  const chosen = chosenScope ? [chosenScope] : scopes;
  const add = (prefix, stem, scope, leaf) => {
    const parent = [...prefix, stem];
    const stamp = localStat(root, parent, true)?.mtimeMs ?? 0;
    candidates.push({ scope, parts: [...parent, leaf, patchPaths[scope].at(-1)], stamp });
  };
  for (const stem of immediateDirectories(root, history)) {
    for (const scope of chosen) add(history, stem, scope, scope);
  }
  for (const stem of immediateDirectories(root, upgrade).filter(name => name.startsWith('upgrade-'))) {
    for (const scope of chosen) add(upgrade, stem, scope, scope === 'web' ? 'profile' : 'user');
  }
  candidates.sort((a, b) => b.stamp - a.stamp || b.parts.join('/').localeCompare(a.parts.join('/')));
  const files = [];
  for (const { scope, parts } of candidates) {
    const file = path.join(root, ...parts);
    try {
      const bytes = localBytes(root, parts);
      if (!bytes) continue;
      const inspected = await inspectBytes(scope, file, bytes, () => checkPatch(root, tools, parts, bytes));
      if (inspected.issue === 'PARSER_UNAVAILABLE') return report([inspected]);
      if (inspected.state !== 'invalid') files.push(inspected);
    } catch (error) {
      if (error.issue !== 'UNSAFE_PATH' && error.code !== 'ENOENT') throw error;
    }
  }
  return report(files);
}

function managedBackupScope(root, file) {
  let parts = path.relative(root, file).split(path.sep);
  if (process.platform === 'win32') parts = parts.map(part => part.toLowerCase());
  if (parts[0] !== 'backup') return undefined;
  if (parts[1] === 'profile-integrity' && parts.length === 5 && validScope(parts[3]) &&
      parts[4] === patchPaths[parts[3]].at(-1)) return parts[3];
  if (parts[1]?.startsWith('upgrade-') && parts.length === 4) {
    if (parts[2] === 'profile' && parts[3] === patchName) return 'web';
    if (parts[2] === 'user' && parts[3] === patchName) return 'user';
    if (parts[2] === 'user' && parts[3] === patchPaths['user-dot'].at(-1)) return 'user-dot';
  }
}

function validatedRestoreBytes(boot, candidate, bytes) {
  // The actual DSH parser accepts a filename. Stage the captured bytes so the
  // same buffer it accepts is committed even when the source changes in flight.
  const staging = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-profile-integrity-'));
  const stagedFile = path.join(staging, patchName);
  try {
    fs.writeFileSync(stagedFile, bytes, { flag: 'wx', mode: 0o600 });
    return parsePatch(boot, candidate, stagedFile);
  } finally {
    fs.rmSync(stagedFile, { force: true });
    fs.rmdirSync(staging);
  }
}

async function restore(root, tools, scope, candidate) {
  const parts = patchPaths[scope];
  const target = path.join(root, ...parts);
  const managedScope = managedBackupScope(root, candidate);
  if (managedScope && managedScope !== scope) return report([fileResult(scope, candidate, 'invalid', 'BACKUP_SCOPE')]);
  let bytes;
  try {
    const stat = fs.lstatSync(candidate, { throwIfNoEntry: false });
    if (!stat) return report([fileResult(scope, candidate, 'invalid', 'BACKUP_MISSING')]);
    if (!stat.isFile()) return report([fileResult(scope, candidate, 'invalid', 'UNSAFE_PATH')]);
    const canonical = fs.realpathSync.native(candidate);
    const canonicalScope = managedBackupScope(root, canonical);
    if (canonicalScope && canonicalScope !== scope) return report([fileResult(scope, candidate, 'invalid', 'BACKUP_SCOPE')]);
    if (managedScope && path.relative(candidate, canonical)) {
      return report([fileResult(scope, candidate, 'invalid', 'UNSAFE_PATH')]);
    }
    bytes = fs.readFileSync(canonical);
  } catch (error) {
    return report([fileResult(scope, candidate, 'invalid', error.issue ?? 'READ_FAILED')]);
  }
  const checked = await inspectBytes(scope, candidate, bytes, async () => validatedRestoreBytes(await tools.boot(), candidate, bytes));
  if (checked.state === 'invalid') return report([checked]);

  let savedCurrent;
  let stage = 'WRITE_FAILED';
  try {
    const { withFileLock, writeFileAtomic } = await tools.atomic();
    localStat(root, parts);
    fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
    const result = await withFileLock(target, async () => {
      const current = localBytes(root, parts);
      if (current) savedCurrent = saveSnapshot(newSnapshot(root), scope, current);
      await writeFileAtomic(target, bytes, { mode: 0o600, dirMode: 0o700 });
      stage = 'VERIFY_FAILED';
      if (!localBytes(root, parts)?.equals(bytes)) throw new IntegrityError('VERIFY_FAILED');
      const restored = await inspectBytes(scope, target, bytes, async () => parsePatch(await tools.boot(), target));
      if (restored.state === 'invalid') throw new IntegrityError('VERIFY_FAILED');
      return restored;
    });
    return report([result], savedCurrent && { savedCurrent });
  } catch (error) {
    return report([fileResult(scope, target, 'invalid', error.issue ?? stage)], savedCurrent && { savedCurrent });
  }
}

async function run(argv) {
  const [action, rootArg, scope, candidate] = argv;
  const argsOk = rootArg && (
    (action === 'check' || action === 'backup') && argv.length === 2
    || action === 'list' && (argv.length === 2 || argv.length === 3 && validScope(scope))
    || action === 'restore' && argv.length === 4 && validScope(scope) && candidate
  );
  if (!argsOk) return report([fileResult('system', '', 'invalid', 'INVALID_ARGUMENTS')]);
  const requestedRoot = path.resolve(rootArg);
  let root;
  try {
    root = fs.realpathSync.native(requestedRoot);
    if (!fs.statSync(root).isDirectory()) throw new Error();
  } catch {
    return report([fileResult('system', requestedRoot, 'invalid', 'INVALID_ROOT')]);
  }
  try {
    const tools = runtimeTools(root);
    if (action === 'check') return await check(root, tools);
    if (action === 'backup') return backup(root);
    if (action === 'list') return await list(root, tools, scope);
    return await restore(root, tools, scope, path.resolve(candidate));
  } catch (error) {
    return report([fileResult('system', root, 'invalid', error.issue ?? 'READ_FAILED')]);
  }
}

function asciiJson(value) {
  return JSON.stringify(value).replace(/[\u007f-\uffff]/g, char => `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`);
}

if (require.main === module) {
  run(process.argv.slice(2)).then(result => {
    process.stdout.write(`${asciiJson(result)}\n`);
    process.exitCode = result.ok ? 0 : 1;
  });
}

module.exports = { run };
