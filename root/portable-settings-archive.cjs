const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
const { readUtf8 } = require('./portable-utf8.cjs');
const { extensionIssue, registered } = require('./portable-extensions.cjs');

const supportedIds = new Set(['llm-deepseek', 'llm-pi-ai', 'agent-default-model', 'mcp-manager']);
const patchFields = new Set(['id', 'config', 'disabled']);
const mcpClient = '@deepseek-ai/dsh-mcp-client';
const mcpFields = new Set(['id', 'name', 'config', 'disabled', 'inject']);

function readYamlModule(root) {
  const fromCli = createRequire(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
  try {
    return fromCli('yaml');
  } catch (error) {
    if (error.code !== 'MODULE_NOT_FOUND') throw error;
    return createRequire(fromCli.resolve('@deepseek-ai/dsh-plugin-manager/operations'))('yaml');
  }
}

function hasOnlyFields(yaml, row, fields) {
  return row.items.every(pair => yaml.isScalar(pair.key) && !pair.key.tag && fields.has(pair.key.value));
}

function plainValue(yaml, value) {
  yaml.visit(value, (_, node) => {
    if (yaml.isAlias(node) || node?.tag ||
        (yaml.isPair(node) && (!yaml.isScalar(node.key) || typeof node.key.value !== 'string')) ||
        (yaml.isScalar(node) && typeof node.value === 'number' && !Number.isFinite(node.value))) {
      throw Error();
    }
  });
  return value.toJSON();
}

function selectMcpInsertions(yaml, row, validate) {
  if (!yaml.isMap(row) || row.tag || row.items.length !== 1 || !yaml.isScalar(row.items[0].key) ||
      row.items[0].key.value !== 'insert' || row.items[0].key.tag) return [];
  const insert = row.get('insert', true);
  if (!yaml.isSeq(insert) || insert.tag) return [];
  const clients = [];
  for (const node of insert.items) {
    if (!yaml.isMap(node) || node.get('name') !== mcpClient) {
      if (validate) throw Error();
      continue;
    }
    if (!hasOnlyFields(yaml, node, mcpFields)) throw Error();
    const client = plainValue(yaml, node);
    if (!yaml.isMap(node.get('config', true)) ||
        !['stdio', 'streamable-http'].includes(client.config.transport) ||
        (client.id !== undefined && typeof client.id !== 'string') ||
        (client.disabled !== undefined && typeof client.disabled !== 'boolean') ||
        (client.inject !== undefined && (!Array.isArray(client.inject) || client.inject.some(service => typeof service !== 'string')))) {
      throw Error();
    }
    clients.push(client);
  }
  return clients;
}

// Select model and MCP settings from the patch without interpreting Cordis expressions.
function selectSettings(yaml, source, validate) {
  const document = yaml.parseDocument(source);
  if (document.errors.length || !yaml.isSeq(document.contents)) throw Error();
  const selected = [];
  for (const row of document.contents.items) {
    const id = yaml.isMap(row) ? row.get('id') : undefined;
    const config = yaml.isMap(row) ? row.get('config', true) : undefined;
    const disabled = yaml.isMap(row) ? row.get('disabled', true) : undefined;
    if (!supportedIds.has(id) || (config === undefined && disabled === undefined)) {
      const insert = selectMcpInsertions(yaml, row, validate);
      if (insert.length) selected.push({ insert });
      else if (validate) throw Error();
      continue;
    }
    if ((config !== undefined && !yaml.isMap(config) && !(yaml.isScalar(config) && config.value === null)) || row.tag ||
        (disabled !== undefined && (!yaml.isScalar(disabled) || disabled.tag || typeof disabled.value !== 'boolean'))) {
      throw Error();
    }
    if (validate && !hasOnlyFields(yaml, row, patchFields)) throw Error();
    const patch = { id };
    if (config !== undefined) patch.config = plainValue(yaml, config);
    if (disabled !== undefined) patch.disabled = disabled.value;
    selected.push(patch);
  }
  if (validate && !selected.length) throw Error();
  return selected;
}

function disableMissingLegacyOpenAlex(root, settings) {
  let changed = false;
  for (const row of settings) {
    for (const client of row.insert ?? []) {
      const { transport, serverName, command, args } = client.config;
      // This older Portable launcher imports a fixed local entry via Node eval.
      // Identify it without executing or interpreting any archived command.
      if (client.disabled || client.id !== 'mcp-openalex' || serverName !== 'openalex' || transport !== 'stdio' ||
          command !== 'node' || !Array.isArray(args) || args[0] !== '-e' || typeof args[1] !== 'string' ||
          !args[1].includes('openalex-mcp-server') || !args[1].includes('node_modules') || !args[1].includes('pathToFileURL')) continue;
      const required = [
        'tools/openalex/node_modules/@cyanheads/openalex-mcp-server/dist/index.js',
        'skills/openalex-guide/SKILL.md',
      ];
      if (required.every(file => fs.statSync(path.join(root, file), { throwIfNoEntry: false })?.isFile())) continue;
      client.disabled = true;
      changed = true;
    }
  }
  return changed;
}

function prepareExtensionBindings(root, settings) {
  const extensions = registered(root);
  const bindings = new Map(extensions.flatMap(extension => {
    const binding = { extension, issue: extensionIssue(root, extension) };
    return extension.mcpServers.map(name => [name, binding]);
  }));
  let disabled = false;
  let changed = false;
  function prepare(config, binding, disable, managedByDsh = false) {
    if (config?.transport !== 'stdio') return;
    const args = config.args;
    const managed = config.command === 'node' && Array.isArray(args) &&
      args[0] === 'portable-tools/portable-extensions.cjs' && args[1] === 'run-local';
    if (!binding && managed) {
      const extension = extensions.find(item => item.id === args[2]);
      binding = { extension, issue: extension ? extensionIssue(root, extension) : 'extension is not registered' };
    }
    if (!binding) return;
    if (binding.issue) {
      disable();
      changed = disabled = true;
      return;
    }
    const { extension } = binding;
    // Only migrate the legacy OpenAlex launcher this repository previously generated.
    if (extension.id === 'openalex' && extension.package === '@cyanheads/openalex-mcp-server' &&
        config.command === 'node' && Array.isArray(args) && args.length === 2 && args[0] === '-e' &&
        typeof args[1] === 'string' && args[1].includes('pathToFileURL') && args[1].includes('openalex-mcp-server')) {
      config.args = ['portable-tools/portable-extensions.cjs', 'run-local', extension.id];
      config.cwd = '${credential:DSH_PORTABLE_ROOT}';
      if (!managedByDsh) config.expandTemplates = true;
      changed = true;
    }
  }
  for (const row of settings) {
    for (const client of row.insert ?? []) {
      if (client.disabled) continue;
      prepare(client.config, bindings.get(client.id) ?? bindings.get(client.config.serverName), () => { client.disabled = true; });
    }
    if (row.id === 'mcp-manager' && row.config?.servers && typeof row.config.servers === 'object') {
      for (const [name, config] of Object.entries(row.config.servers)) {
        if (config?.enabled !== false) prepare(config, bindings.get(name), () => { config.enabled = false; }, true);
      }
    }
  }
  return { changed, disabled };
}

module.exports = { prepareExtensionBindings };
if (require.main === module) {
const [mode, root, ...files] = process.argv.slice(2);
let current;
try {
  const yaml = readYamlModule(root);
  const entries = [];
  let legacyOpenAlexDisabled = false;
  let extensionsDisabled = false;
  for (const file of files) {
    current = file;
    const target = path.join(root, file);
    const source = readUtf8(target);
    const validate = mode !== 'export';
    if (validate) JSON.parse(source);
    const selected = selectSettings(yaml, source, validate);
    if (selected.length && mode === 'export') {
      // JSON is valid YAML and carries no Cordis tags. Keep the snapshot in memory until ZIP creation.
      const bytes = Buffer.from(JSON.stringify(selected, null, 2) + '\n');
      entries.push({ relative: file, encoded: bytes.toString('base64') });
    } else if (mode === 'prepare-restore') {
      const bindings = prepareExtensionBindings(root, selected);
      const legacyDisabled = disableMissingLegacyOpenAlex(root, selected);
      if (bindings.changed || legacyDisabled) fs.writeFileSync(target, JSON.stringify(selected, null, 2) + '\n');
      legacyOpenAlexDisabled ||= legacyDisabled;
      extensionsDisabled ||= bindings.disabled;
    }
  }
  if (mode === 'export') process.stdout.write(JSON.stringify(entries));
  if (legacyOpenAlexDisabled) console.log('legacy-openalex-disabled');
  if (extensionsDisabled) console.log('portable-extensions-disabled');
} catch {
  // YAML parser diagnostics can include source text and credentials. Report only the path.
  if (current) process.stdout.write(current);
  process.exitCode = 1;
}
}
