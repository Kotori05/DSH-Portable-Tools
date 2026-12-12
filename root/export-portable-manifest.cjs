const fs = require('node:fs');
const path = require('node:path');
const text = require('./portable-i18n.cjs');
const { readJson: readPortableJson } = require('./portable-utf8.cjs');
const { readProfile } = require('./portable-locks.cjs');
const { exportExtensions } = require('./portable-extensions.cjs');

const packageName = /^(?:@[a-z0-9_][a-z0-9_.-]*\/)?[a-z0-9_][a-z0-9_.-]*$/;
const registrySpec = /^[a-zA-Z0-9.*~^<>=| +_-]+$/;
const exactVersion = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)?(?:\+[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)?$/;
const githubSpec = /^github:([a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+)(?:#([a-zA-Z0-9_./-]+))?$/;
const githubTarball = /^https:\/\/codeload\.github\.com\/([a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+)\/tar\.gz\/([0-9a-f]{40})$/i;

function assertLocal(file) {
  const stat = fs.lstatSync(file);
  if (stat.isSymbolicLink()) throw Error(text('Deployment manifest export cannot follow a linked path: {file}', { file }));
}

function readJson(file) {
  assertLocal(file);
  return readPortableJson(file);
}

function pinDependency(dir, lock, name, spec) {
  if (typeof spec === 'string') {
    if (githubTarball.test(spec)) return spec;
    const github = spec.match(githubSpec);
    if (github) {
      const pinned = lock?.importers['.'].dependencies?.[name]?.version?.match(githubTarball);
      if (pinned?.[1].toLowerCase() === github[1].toLowerCase()) return pinned[0];
      if (/^[0-9a-f]{40}$/i.test(github[2] ?? '')) return `https://codeload.github.com/${github[1]}/tar.gz/${github[2]}`;
    } else if (registrySpec.test(spec)) {
      const installedFile = path.join(dir, 'node_modules', name, 'package.json');
      if (fs.existsSync(installedFile)) {
        const info = readJson(installedFile);
        if (info.name === name && exactVersion.test(info.version)) return info.version;
      } else if (exactVersion.test(spec)) {
        return spec;
      }
    }
  }
  throw Error(text('Could not pin {name} to an installed npm version or a public GitHub commit.', { name }));
}

function exportManifest(root) {
  const core = readJson(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
  if (core.name !== '@deepseek-ai/dsh' || !exactVersion.test(core.version)) throw Error(text('Could not read the installed DSH version.'));
  const profilesDir = path.join(root, 'data', 'profiles');
  const profiles = [];
  if (fs.existsSync(profilesDir)) {
    assertLocal(path.dirname(profilesDir));
    assertLocal(profilesDir);
    for (const name of fs.readdirSync(profilesDir).sort()) {
      if (name.startsWith('.')) continue;
      const dir = path.join(profilesDir, name);
      const manifestPath = path.join(dir, 'package.json');
      if (!fs.existsSync(manifestPath)) continue;
      assertLocal(dir);
      assertLocal(manifestPath);
      const lockPath = path.join(dir, 'pnpm-lock.yaml');
      if (fs.existsSync(lockPath)) assertLocal(lockPath);
      const { manifest, lock } = readProfile(dir, lockPath, root);
      if (Object.keys(manifest.devDependencies || {}).length || Object.keys(manifest.optionalDependencies || {}).length) {
        throw Error(text('Profile {name} contains optional or development dependencies that cannot be exported as a deployment manifest.', { name }));
      }
      const dependencies = Object.create(null);
      for (const [pkg, spec] of Object.entries(manifest.dependencies || {})) {
        if (!packageName.test(pkg)) throw Error(text('Invalid package name in Profile {name}.', { name }));
        dependencies[pkg] = pinDependency(dir, lock, pkg, spec);
      }
      const bundles = manifest.dsh?.profile?.bundles ?? [];
      if (!Array.isArray(bundles) || bundles.some(pkg => typeof pkg !== 'string' || !packageName.test(pkg))) {
        throw Error(text('Invalid bundle list in Profile {name}.', { name }));
      }
      // An initialized Profile can hold model/MCP settings even without packages.
      profiles.push({ name, dependencies, bundles });
    }
  }
  const extensions = exportExtensions(root);
  return { schemaVersion: extensions.length ? 2 : 1, dshVersion: core.version, nodeVersion: process.versions.node, profiles,
    ...(extensions.length ? { extensions } : {}) };
}

try {
  const manifest = exportManifest(process.argv[2]);
  const json = JSON.stringify(manifest).replace(/[^\x00-\x7f]/g, character =>
    `\\u${character.charCodeAt(0).toString(16).padStart(4, '0')}`);
  if (json.length + 1 > 1024 * 1024) throw Error('Deployment manifest exceeds 1 MiB. Select fewer extension skill files.');
  process.stdout.write(json);
} catch (error) {
  console.error(`[Portable] ${error.message}`);
  process.exitCode = 1;
}
