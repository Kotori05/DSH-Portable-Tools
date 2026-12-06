const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const text = require('./portable-i18n.cjs');

const packageName = '@cyanheads/openalex-mcp-server';
const binName = 'openalex-mcp-server';
const pluginName = '@deepseek-ai/dsh-mcp-client';
const project = path.join(__dirname, 'tools', 'openalex');
const moduleDir = path.join(project, 'node_modules', packageName);
const manifestPath = path.join(project, 'package.json');
const lockPath = path.join(project, 'package-lock.json');

function readJson(file) {
  return JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
}

function isInside(parent, child) {
  const relative = path.relative(parent, child);
  return relative && relative !== '..' && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

function findEntry() {
  const pkg = readJson(path.join(moduleDir, 'package.json'));
  if (pkg.name !== packageName) throw new Error(text('Unexpected OpenAlex package name.'));
  const relative = (typeof pkg.bin === 'string' ? pkg.bin : pkg.bin?.[binName]) || pkg.main;
  if (typeof relative !== 'string' || path.isAbsolute(relative)) {
    throw new Error(text('OpenAlex package has no relative bin or main entry.'));
  }
  const realProject = fs.realpathSync(project);
  const realPackage = fs.realpathSync(moduleDir);
  const entry = fs.realpathSync(path.resolve(moduleDir, relative));
  if (!isInside(fs.realpathSync(__dirname), realProject) || !isInside(realProject, realPackage)
    || !isInside(realPackage, entry) || !fs.statSync(entry).isFile()) {
    throw new Error(text('OpenAlex package or entry resolves outside its portable directory.'));
  }
  return entry;
}

async function findManagedRow() {
  const home = path.join(__dirname, 'data');
  const files = [path.join(home, 'profiles', 'web', 'cordis.patch.yml'), path.join(home, 'cordis.patch.yml')];
  if (!files.some(file => fs.existsSync(file))) return undefined;
  const { composeEntries, loadOptionalPatches } = await import('@deepseek-ai/dsh-app-boot');
  let rows;
  try {
    rows = composeEntries(files.map(file => loadOptionalPatches('portable', file) || []));
  } catch {
    throw new Error(text('Unable to read the user patch layers while checking OpenAlex.'));
  }
  const row = rows.find(candidate => candidate.id === 'mcp-openalex' && candidate.name === pluginName);
  if (!row?.config || (row.disabled !== undefined && row.disabled !== null && row.disabled !== false)) return undefined;
  const { serverName, transport, command, args, env = {} } = row.config;
  if (serverName !== 'openalex' || transport !== 'stdio' || !Array.isArray(args)) return undefined;
  const legacyCode = typeof args[1] === 'string' ? args[1].replace(/\s+/g, '') : '';
  const oldLauncher = [
    "constp=require('node:path'),f=require('node:fs'),u=require('node:url');",
    "constroot=p.resolve(p.dirname(process.execPath),'..','..');",
    "constkey=p.join(root,'config','openalex.key');",
    "if(f.existsSync(key))process.env.OPENALEX_API_KEY=f.readFileSync(key,'utf8').trim();",
    "constentry=p.join(root,'tools','openalex','node_modules','@cyanheads','openalex-mcp-server','dist','index.js');",
    'import(u.pathToFileURL(entry).href).catch(e=>{console.error(e);process.exitCode=1})',
  ].join('');
  const legacy = command === 'node' && args.length === 2 && args[0] === '-e' && legacyCode === oldLauncher;
  const wrapper = args.length === 1 && typeof args[0] === 'string'
    && path.normalize(args[0]).endsWith('portable-openalex.cjs');
  if (!legacy && !wrapper) return undefined;
  // The launch overlay is written to disk. Only copy known, non-secret settings.
  if (Object.entries(env || {}).some(([name, value]) =>
    !['MCP_TRANSPORT_TYPE', 'MCP_LOG_LEVEL'].includes(name) || typeof value !== 'string')) return undefined;
  return row;
}

function checkInstall() {
  const entry = findEntry();
  if (fs.existsSync(lockPath)) {
    const packages = readJson(lockPath).packages || {};
    for (const [relative, item] of Object.entries(packages)) {
      if (!/^(?:node_modules\/(?:@[^/]+\/)?[^/]+)(?:\/node_modules\/(?:@[^/]+\/)?[^/]+)*$/.test(relative)
        || item.dev || item.optional || item.devOptional || !item.version) continue;
      const installed = readJson(path.join(project, relative, 'package.json'));
      if (installed.version !== item.version) throw new Error(text('Locked version mismatch for {relative}.', { relative }));
    }
  }
  return entry;
}

async function main() {
  const [mode, overlayPath, action] = process.argv.slice(2);
  if (mode === '--check-install') {
    console.log(checkInstall());
    return;
  }
  if (mode === '--inspect' || mode === '--overlay') {
    const row = await findManagedRow();
    if (mode === '--overlay') {
      if (!row) throw new Error(text('The managed OpenAlex configuration changed during startup.'));
      const patch = { id: row.id, name: row.name };
      if (action === 'disable') {
        patch.disabled = true;
      } else {
        patch.config = { ...row.config, command: process.execPath, args: [__filename] };
      }
      fs.writeFileSync(overlayPath, JSON.stringify([patch]), { flag: 'wx' });
      return;
    }
    const result = {
      configured: Boolean(row),
      manifest: fs.existsSync(manifestPath),
      lock: fs.existsSync(lockPath),
      entry: null,
      problem: null,
    };
    if (row) {
      try { result.entry = checkInstall(); } catch (error) { result.problem = error.message; }
    }
    // Windows PowerShell 5.1 may decode native stdout using a DBCS code page.
    // ASCII escapes keep JSON backslashes and Unicode paths intact on that stream.
    console.log(JSON.stringify(result).replace(/[^\x00-\x7f]/g, char =>
      `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`));
    return;
  }

  const entry = findEntry();
  const keyFile = path.join(__dirname, 'config', 'openalex.key');
  if (fs.existsSync(keyFile)) process.env.OPENALEX_API_KEY = fs.readFileSync(keyFile, 'utf8').trim();
  await import(pathToFileURL(entry).href);
}

main().catch(error => {
  console.error(`[OpenAlex] ${error.message}`);
  process.exitCode = 1;
});
