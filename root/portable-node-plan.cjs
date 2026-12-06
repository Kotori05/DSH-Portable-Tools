const fs = require('node:fs');
const text = require('./portable-i18n.cjs');

function matchesPlatform(list, value) {
  if (!Array.isArray(list) || !list.length) return true;
  if (list.includes(`!${value}`)) return false;
  const allowed = list.filter(item => !item.startsWith('!'));
  return !allowed.length || allowed.includes(value) || allowed.includes('any');
}

function getRequirements(lock, arch, targetVersion, semver) {
  const target = lock.packages?.['node_modules/@deepseek-ai/dsh'];
  if (target?.version !== targetVersion) throw new Error(text('The staged dependency lock does not contain the selected DSH version.'));
  const constraints = [];
  const seen = new Set();
  for (const [location, pkg] of Object.entries(lock.packages)) {
    if (pkg.optional || !matchesPlatform(pkg.os, 'win32') || !matchesPlatform(pkg.cpu, arch)) continue;
    for (const engine of ['node', 'npm']) {
      const range = pkg.engines?.[engine];
      if (range === undefined) continue;
      const packageName = pkg.name || location.split('node_modules/').at(-1);
      if (typeof range !== 'string' || !semver.validRange(range)) {
        const name = packageName || text('(Portable root)');
        throw new Error(text('{name} has an invalid engines.{engine} requirement.', { name, engine }));
      }
      const name = packageName || '(Portable root)';
      const key = JSON.stringify([name, pkg.version, engine, range]);
      if (seen.has(key)) continue;
      seen.add(key);
      constraints.push({ name, version: pkg.version, engine, range });
    }
  }
  return constraints;
}

function plan(lock, input, semver) {
  const { node, npm, arch, target, requested, releases = [] } = input;
  if (!semver.valid(node) || !semver.valid(npm)) throw new Error(text('Cannot read the installed Portable Node/npm versions.'));
  const required = getRequirements(lock, arch, target, semver);
  const failures = (nodeVersion, npmVersion) => required.filter(({ engine, range }) =>
    !semver.satisfies(engine === 'node' ? nodeVersion : npmVersion, range));
  const blockers = failures(node, npm);
  if (!blockers.length && (!requested || requested === node)) return { blockers, needsRuntime: false };

  const fileArch = { x64: 'x64', arm64: 'arm64', ia32: 'x86' }[arch];
  if (!fileArch) throw new Error(text('Automatic Windows Node upgrades do not support architecture {arch}.', { arch }));
  const releaseList = typeof releases === 'string' ? JSON.parse(releases) : releases;
  if (!Array.isArray(releaseList)) throw new Error(text('The Node.js release index is not an array.'));
  const candidates = releaseList.filter(release => {
    if (!/^v\d+\.\d+\.\d+$/.test(release.version) || !semver.valid(release.npm) ||
      !release.files?.includes(`win-${fileArch}-zip`)) return false;
    const version = release.version.slice(1);
    if (requested ? version !== requested : !semver.gt(version, node)) return false;
    return failures(version, release.npm).length === 0;
  });
  // Prefer LTS, keeping the current major when it still has a compatible release.
  candidates.sort((a, b) => Number(!!b.lts) - Number(!!a.lts)
    || Number(semver.major(b.version) === semver.major(node)) - Number(semver.major(a.version) === semver.major(node))
    || semver.rcompare(a.version, b.version));
  const release = candidates[0];
  const candidate = release ? { node: release.version.slice(1), npm: release.npm, arch, fileArch } : null;
  return { blockers, needsRuntime: true, candidate };
}

try {
  const [semverPath, lockPath, inputPath] = process.argv.slice(2);
  const read = file => JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
  const result = plan(read(lockPath), read(inputPath), require(semverPath));
  process.stdout.write(JSON.stringify(result).replace(/[^\x00-\x7f]/g, char =>
    `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`));
} catch (error) {
  console.error(`[NODE] ${error.message}`);
  process.exitCode = 1;
}
