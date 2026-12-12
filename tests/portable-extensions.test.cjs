const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { test } = require('node:test');
const tools = path.resolve(__dirname, '../root');
const { exportExtensions } = require(path.join(tools, 'portable-extensions.cjs'));

const extension = {
  id: 'fixture', package: '@example/server', version: '1.2.3', entry: 'lib/start.js',
  platforms: ['win32', 'linux'], skills: ['skills/fixture/SKILL.md'],
  mcpServers: ['fixture-mcp'], credentials: ['FIXTURE_TOKEN'],
};
const lock = {
  lockfileVersion: 3,
  packages: {
    '': { dependencies: { [extension.package]: extension.version } },
    [`node_modules/${extension.package}`]: {
      version: extension.version, resolved: 'https://registry.npmjs.org/@example/server/-/server-1.2.3.tgz',
      integrity: 'sha512-YQ==', arbitraryMetadata: 'ignored-value',
    },
  },
};

function temporary(t) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-extensions-test-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  return directory;
}

function write(root, file, contents) {
  const target = path.join(root, file);
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, typeof contents === 'string' ? contents : JSON.stringify(contents));
  return target;
}

function fixture(t) {
  const root = temporary(t);
  write(root, 'portable-extensions.json', { schemaVersion: 1, extensions: [extension] });
  write(root, 'tools/fixture/package-lock.json', lock);
  write(root, extension.skills[0], '---\nname: fixture\n---\nExample skill.\n');
  write(root, 'config/example.key', 'synthetic-key-must-not-export');
  write(root, 'node_modules/@deepseek-ai/dsh/package.json', { name: '@deepseek-ai/dsh', version: '1.2.3' });
  return root;
}

function command(script, ...args) {
  const result = spawnSync(process.execPath, [script, ...args], { encoding: 'utf8', env: { ...process.env, NODE_OPTIONS: '', NODE_PATH: '' } });
  assert.ifError(result.error);
  return result;
}

test('disables only unavailable local bindings and preserves unrelated transports', t => {
  const root = fixture(t);
  const { prepareExtensionBindings } = require(path.join(tools, 'portable-settings-archive.cjs'));
  const local = { id: 'fixture-mcp', config: { transport: 'stdio', command: 'node' } };
  const remote = { id: 'fixture-mcp', config: { transport: 'streamable-http', url: 'https://example.invalid/' } };
  const managed = { transport: 'stdio', command: 'node', enabled: true };
  const unrelated = { transport: 'stdio', command: 'external' };
  const rows = [{ insert: [local, remote] }, { id: 'mcp-manager', config: { servers: { 'fixture-mcp': managed, other: unrelated } } }];
  assert.equal(prepareExtensionBindings(root, rows).disabled, true);
  assert.equal(local.disabled, true);
  assert.equal(managed.enabled, false);
  assert.equal(remote.disabled, undefined);
  assert.equal(unrelated.enabled, undefined);
  installFixtureEntry(root);
  assert.equal(prepareExtensionBindings(root, rows).changed, false);
  assert.equal(local.disabled, true);
});

test('registers legacy OpenAlex and replaces its old eval command without executing it', t => {
  const root = temporary(t);
  const name = '@cyanheads/openalex-mcp-server';
  const packages = { '': { dependencies: { [name]: '0.11.3' } }, [`node_modules/${name}`]: {
    version: '0.11.3', integrity: 'sha512-YQ==', resolved: 'https://registry.npmjs.org/@cyanheads/openalex-mcp-server/-/openalex-mcp-server-0.11.3.tgz',
  } };
  write(root, 'tools/openalex/package-lock.json', { lockfileVersion: 3, packages });
  write(root, 'skills/openalex-guide/SKILL.md', 'Example');
  write(root, `tools/openalex/node_modules/${name}/package.json`, { name, version: '0.11.3' });
  write(root, `tools/openalex/node_modules/${name}/dist/index.js`, 'throw Error();');
  const { registerOpenAlex } = require(path.join(tools, 'portable-extensions.cjs'));
  const { prepareExtensionBindings } = require(path.join(tools, 'portable-settings-archive.cjs'));
  registerOpenAlex(root);
  const config = { transport: 'stdio', serverName: 'openalex', command: 'node', args: ['-e', 'pathToFileURL(node_modules/openalex-mcp-server)'] };
  const rows = [{ insert: [{ id: 'mcp-openalex', config }] }];
  assert.deepEqual(prepareExtensionBindings(root, rows), { changed: true, disabled: false });
  assert.deepEqual(config.args, ['portable-tools/portable-extensions.cjs', 'run-local', 'openalex']);
  assert.equal(config.cwd, '${credential:DSH_PORTABLE_ROOT}');
  assert.equal(config.expandTemplates, true);
});

function installFixtureEntry(root) {
  const folder = `tools/${extension.id}/node_modules/${extension.package}`;
  write(root, `${folder}/package.json`, { name: extension.package, version: extension.version });
  write(root, `${folder}/${extension.entry}`, 'console.log(JSON.stringify({cwd: process.cwd(), argument: process.argv[2]}));');
}

test('exports a version 2 deployment manifest with declared skills and lock, excluding unrelated files', t => {
  const root = fixture(t);
  const result = command(path.join(tools, 'export-portable-manifest.cjs'), root);
  assert.equal(result.status, 0, result.stderr);
  const manifest = JSON.parse(result.stdout);
  assert.equal(manifest.schemaVersion, 2);
  assert.deepEqual(manifest.extensions, exportExtensions(root));
  assert.equal(manifest.extensions[0].skillFiles[extension.skills[0]], fs.readFileSync(path.join(root, extension.skills[0]), 'utf8'));
  assert.doesNotMatch(result.stdout, /synthetic-key-must-not-export|ignored-value/);
  fs.unlinkSync(path.join(root, 'portable-extensions.json'));
  const legacy = command(path.join(tools, 'export-portable-manifest.cjs'), root);
  assert.equal(JSON.parse(legacy.stdout).schemaVersion, 1);
});

test('validates manifest input and rejects unsafe paths or sources', t => {
  const root = fixture(t);
  const [bundle] = exportExtensions(root);
  const file = path.join(root, 'manifest.json');
  const validate = item => {
    write(root, 'manifest.json', { schemaVersion: 2, extensions: [item] });
    return command(path.join(tools, 'portable-extensions.cjs'), 'validate', file).status;
  };
  assert.equal(validate(bundle), 0);
  assert.equal(validate({ ...bundle, entry: '../start.js' }), 1);
  assert.equal(validate({ ...bundle, skills: ['config/example.key'] }), 1);
  const bad = structuredClone(bundle);
  bad.lock = bad.lock.replace('https://registry.npmjs.org/@example/server/-/server-1.2.3.tgz', 'file:///unsafe.tgz');
  assert.equal(validate(bad), 1);
  const badTransitive = structuredClone(bundle);
  const altered = JSON.parse(badTransitive.lock);
  altered.packages[`node_modules/${extension.package}`].dependencies = { external: 'git+https://example.invalid/repo' };
  badTransitive.lock = JSON.stringify(altered);
  assert.equal(validate(badTransitive), 1);
});

test('checks an existing local MCP, restores a declared skill and launches independently of cwd', t => {
  const root = fixture(t);
  const [bundle] = exportExtensions(root);
  const file = write(root, 'manifest.json', { schemaVersion: 2, extensions: [bundle] });
  installFixtureEntry(root);
  fs.unlinkSync(path.join(root, extension.skills[0]));
  const helper = path.join(tools, 'portable-extensions.cjs');
  const result = command(helper, 'install', root, file);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(path.join(root, extension.skills[0]), 'utf8'), bundle.skillFiles[extension.skills[0]]);
  const check = command(helper, 'doctor', root);
  assert.match(check.stdout, /files and Node compatibility verified/);
  assert.match(check.stdout, /credential FIXTURE_TOKEN/);
  for (const source of ['portable-extensions.cjs', 'portable-utf8.cjs']) {
    write(root, `portable-tools/${source}`, fs.readFileSync(path.join(tools, source), 'utf8'));
  }
  const launch = command(path.join(root, 'portable-tools/portable-extensions.cjs'), 'run-local', extension.id, 'argument with space');
  assert.equal(launch.status, 0, launch.stderr);
  assert.deepEqual(JSON.parse(launch.stdout), { cwd: fs.realpathSync(root), argument: 'argument with space' });
  write(root, extension.skills[0], 'Existing local edits');
  assert.equal(command(helper, 'install', root, file).status, 2);
  assert.equal(fs.readFileSync(path.join(root, extension.skills[0]), 'utf8'), 'Existing local edits');
});
