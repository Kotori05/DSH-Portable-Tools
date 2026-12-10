'use strict';

// Run with DSH's Node: node --test --test-isolation=none portable-migration/tests/portable-profile-integrity.test.cjs
// DSH_INSTALL_DIR must point to the installed @deepseek-ai/dsh package.
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const { test } = require('node:test');
const { pathToFileURL } = require('node:url');
const { run } = require('../root/portable-profile-integrity.cjs');

const patchName = 'cordis.patch.yml';
const bom = Buffer.from([0xef, 0xbb, 0xbf]);
const badUtf8 = Buffer.concat([bom, Buffer.from('# invalid: '), Buffer.from([0xc3, 0x28])]);
const patchLines = ['# 中文配置注释', '- id: fixture', '  config:', '    标题: "便携配置"', '    expr: !!js "1 + 1"', ''];

function stageRuntime(root) {
  assert.ok(process.env.DSH_INSTALL_DIR, 'Set DSH_INSTALL_DIR to the installed @deepseek-ai/dsh package');
  const sourceCli = fs.realpathSync(process.env.DSH_INSTALL_DIR);
  const readManifest = dir => JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
  assert.equal(readManifest(sourceCli).name, '@deepseek-ai/dsh');
  const stagedPackages = new Map();

  function stage(name, requester, optional = false) {
    const requireFrom = createRequire(path.join(requester, 'package.json'));
    const source = requireFrom.resolve.paths(name)
      .map(dir => path.join(dir, name))
      .find(dir => fs.existsSync(path.join(dir, 'package.json')));
    if (!source && optional) return;
    assert.ok(source, `Cannot find installed ${name} from ${requester}`);
    const canonical = fs.realpathSync(source);
    const previous = stagedPackages.get(name);
    if (previous) {
      assert.equal(canonical, previous, `Fixture needs a single installed version of ${name}`);
      return;
    }
    stagedPackages.set(name, canonical);
    fs.cpSync(canonical, path.join(root, 'node_modules', name), {
      recursive: true,
      dereference: true,
      filter: entry => path.basename(entry) !== 'node_modules',
    });
    const manifest = readManifest(canonical);
    for (const dependency of Object.keys(manifest.dependencies ?? {})) stage(dependency, canonical);
    for (const peer of Object.keys(manifest.peerDependencies ?? {})) {
      stage(peer, canonical, manifest.peerDependenciesMeta?.[peer]?.optional);
    }
  }

  stage('@deepseek-ai/dsh-app-boot', sourceCli);
  stage('yaml', sourceCli);
  return createRequire(path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'));
}

function put(file, bytes) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, bytes);
}

function row(scope, file, state, issue, position) {
  return { scope, path: file, state, ...(issue && { issue }), ...position };
}

test('v17 portable profile integrity with installed DSH parsers and atomic writer', async t => {
  const testsDirectory = fs.realpathSync(__dirname);
  const root = fs.realpathSync(fs.mkdtempSync(path.join(testsDirectory, '测试 便携配置-')));
  t.after(() => {
    assert.equal(path.dirname(root), testsDirectory);
    assert.match(path.basename(root), /^测试 便携配置-/);
    fs.rmSync(root, { recursive: true, force: true });
  });
  const fixtureRequire = stageRuntime(root);
  const bootPath = fixtureRequire.resolve('@deepseek-ai/dsh-app-boot');
  const atomicPath = createRequire(bootPath).resolve('@deepseek-ai/dsh-atomic-write');
  for (const resolved of [bootPath, fixtureRequire.resolve('yaml'), atomicPath]) {
    assert.ok(resolved.startsWith(path.join(root, 'node_modules') + path.sep), resolved);
  }
  const bootVersion = fixtureRequire('@deepseek-ai/dsh-app-boot/package.json').version;
  const yamlVersion = fixtureRequire('yaml/package.json').version;
  const atomicVersion = fixtureRequire('@deepseek-ai/dsh-atomic-write/package.json').version;
  t.diagnostic(`Staged dsh-app-boot ${bootVersion}, yaml ${yamlVersion}, dsh-atomic-write ${atomicVersion}`);

  const userPatch = path.join(root, 'data', patchName);
  const userDotPatch = path.join(root, 'data', `.${patchName}`);
  const webDir = path.join(root, 'data', 'profiles', 'web');
  const webPatch = path.join(webDir, patchName);
  const manifest = path.join(webDir, 'package.json');
  const workspace = path.join(webDir, 'pnpm-workspace.yaml');
  const manifestBytes = Buffer.from('{\n  "name": "测试便携配置",\n  "dsh": {"profile": {"bundles": []}}\n}\n');
  const workspaceBytes = Buffer.from('# 工作区注释\r\npackages:\n  - "模块/*"\r\n');
  const userBytes = Buffer.concat([bom, Buffer.from(patchLines.join('\r\n'))]);
  const webBytes = Buffer.from(patchLines.join('\n').replace('\n', '\r\n'));
  const check = () => run(['check', root]);
  const get = (result, file) => result.files.find(entry => entry.path === file);
  const restore = (scope, candidate) => run(['restore', root, scope, candidate]);
  const snapshotParent = path.join(root, 'backup', 'profile-integrity');

  const resetProfile = () => {
    put(userPatch, userBytes);
    put(webPatch, webBytes);
    put(manifest, manifestBytes);
    put(workspace, workspaceBytes);
  };
  resetProfile();

  await t.test('accepts Chinese path, comments, config and BOM/newline combinations without changing bytes', async t => {
    t.after(resetProfile);
    for (const prefix of [Buffer.alloc(0), bom]) {
      for (const newline of ['\n', '\r\n']) {
        const bytes = Buffer.concat([prefix, Buffer.from(patchLines.join(newline))]);
        put(userPatch, bytes);
        put(webPatch, webBytes);
        const result = await check();
        assert.deepEqual(result, {
          ok: true,
          files: [row('user', userPatch, 'ok'), row('user-dot', userDotPatch, 'missing'), row('web', webPatch, 'ok'),
            row('profile-manifest', manifest, 'ok'), row('profile-workspace', workspace, 'ok')],
        });
        assert.deepEqual(fs.readFileSync(userPatch), bytes);
        assert.deepEqual(fs.readFileSync(webPatch), webBytes);
      }
    }
    put(workspace, Buffer.concat([bom, workspaceBytes]));
    assert.equal(get(await check(), workspace).state, 'ok');
    put(workspace, workspaceBytes);
    put(manifest, Buffer.concat([bom, manifestBytes]));
    const result = await check();
    assert.equal(result.ok, false);
    assert.deepEqual(get(result, manifest), row('profile-manifest', manifest, 'invalid', 'JSON_BOM', { line: 1, column: 1 }));
  });

  await t.test('rejects malformed UTF-8 and reports mojibake as advisory', async t => {
    t.after(resetProfile);
    put(userPatch, badUtf8);
    put(webPatch, Buffer.concat([bom, Buffer.from(patchLines.join('\r\n').replace('便携配置', '浣犲ソ'))]));
    const result = await check();
    assert.equal(result.ok, false);
    assert.deepEqual(get(result, userPatch), row('user', userPatch, 'invalid', 'INVALID_UTF8'));
    assert.deepEqual(get(result, webPatch), row('web', webPatch, 'suspect', 'SUSPECT_MOJIBAKE', { line: 4, column: 10 }));
    assert.doesNotMatch(JSON.stringify(result), /浣犲ソ/);
    put(userPatch, userBytes);
    assert.equal((await check()).ok, true);
  });

  await t.test('reports precise YAML positions without exposing patch or workspace content', async t => {
    t.after(resetProfile);
    put(userPatch, '# 中文注释\r\n- id: fixture\n  config: {}\r\n  id: SECRET_PATCH_PAYLOAD\n');
    put(workspace, '# 工作区注释\r\npackages: []\npackages: [SECRET_WORKSPACE_PAYLOAD]\r\n');
    const result = await check();
    assert.equal(result.ok, false);
    assert.deepEqual(get(result, userPatch), row('user', userPatch, 'invalid', 'YAML_SYNTAX', { line: 4, column: 3 }));
    assert.deepEqual(get(result, workspace), row('profile-workspace', workspace, 'invalid', 'YAML_SYNTAX', { line: 3, column: 1 }));
    assert.doesNotMatch(JSON.stringify(result), /SECRET_PATCH_PAYLOAD|SECRET_WORKSPACE_PAYLOAD/);
  });

  const backups = {};
  await t.test('backs up both patch scopes together and lists candidates by scope', async () => {
    const result = await run(['backup', root]);
    assert.equal(result.ok, true);
    assert.equal(result.files.length, 3);
    assert.deepEqual(get(result, userDotPatch), row('user-dot', userDotPatch, 'missing'));
    for (const [scope, bytes] of [['user', userBytes], ['web', webBytes]]) {
      const entry = result.files.find(file => file.scope === scope);
      assert.equal(entry.state, 'ok');
      assert.equal(path.basename(entry.path), patchName);
      assert.equal(path.basename(path.dirname(entry.path)), scope);
      assert.equal(path.dirname(path.dirname(path.dirname(entry.path))), snapshotParent);
      assert.deepEqual(fs.readFileSync(entry.path), bytes);
      backups[scope] = entry.path;
      const listed = await run(['list', root, scope]);
      assert.deepEqual(listed, { ok: true, files: [row(scope, entry.path, 'ok')] });
    }
    assert.equal(path.dirname(path.dirname(backups.user)), path.dirname(path.dirname(backups.web)));
  });

  await t.test('rejects invalid and wrong-scope backups without replacing or backing up the target', async () => {
    const invalid = path.join(snapshotParent, '坏备份', 'user', patchName);
    put(invalid, badUtf8);
    const before = fs.readdirSync(snapshotParent).sort();
    assert.deepEqual(await restore('user', invalid), {
      ok: false, files: [row('user', invalid, 'invalid', 'INVALID_UTF8')],
    });
    put(invalid, '- id: fixture\r\n  config: {}\n  id: SECRET_INVALID_BACKUP\r\n');
    assert.deepEqual(await restore('user', invalid), {
      ok: false, files: [row('user', invalid, 'invalid', 'YAML_SYNTAX', { line: 3, column: 3 })],
    });
    for (const [scope, other] of [['user', 'web'], ['web', 'user']]) {
      assert.deepEqual(await restore(scope, backups[other]), {
        ok: false, files: [row(scope, backups[other], 'invalid', 'BACKUP_SCOPE')],
      });
    }
    const upgradeBackup = path.join(root, 'backup', 'upgrade-旧版本', 'profile', patchName);
    put(upgradeBackup, webBytes);
    const webCandidates = await run(['list', root, 'web']);
    assert.equal(webCandidates.ok, true);
    assert.deepEqual(get(webCandidates, upgradeBackup), row('web', upgradeBackup, 'ok'));
    assert.deepEqual(await restore('user', upgradeBackup), {
      ok: false, files: [row('user', upgradeBackup, 'invalid', 'BACKUP_SCOPE')],
    });
    assert.deepEqual(await run(['list', root, 'user']), { ok: true, files: [row('user', backups.user, 'ok')] });
    assert.deepEqual(fs.readFileSync(userPatch), userBytes);
    assert.deepEqual(fs.readFileSync(webPatch), webBytes);
    assert.deepEqual(fs.readdirSync(snapshotParent).sort(), before);
  });

  await t.test('restores both scopes and saves the exact corrupt bytes before replacement', async () => {
    for (const [scope, target, good] of [['user', userPatch, userBytes], ['web', webPatch, webBytes]]) {
      const corrupt = Buffer.concat([badUtf8, Buffer.from(`\r\n# ${scope} 损坏\n`)]);
      put(target, corrupt);
      const result = await restore(scope, backups[scope]);
      assert.equal(result.ok, true, JSON.stringify(result));
      assert.deepEqual(result.files, [row(scope, target, 'ok')]);
      assert.ok(result.savedCurrent);
      assert.notEqual(result.savedCurrent, backups[scope]);
      assert.equal(path.basename(path.dirname(result.savedCurrent)), scope);
      assert.equal(path.dirname(path.dirname(path.dirname(result.savedCurrent))), snapshotParent);
      assert.deepEqual(fs.readFileSync(result.savedCurrent), corrupt);
      assert.deepEqual(fs.readFileSync(target), good);
      assert.deepEqual(fs.readFileSync(backups[scope]), good);
      assert.ok(!fs.readdirSync(path.dirname(target)).some(name => name.startsWith(`${patchName}.`)));
    }
    assert.equal((await check()).ok, true);
  });

  await t.test('Windows entry points validate configuration and pass Web startup arguments', { skip: process.platform !== 'win32' }, t => {
    t.after(resetProfile);
    const tools = path.resolve(__dirname, '..', 'root');
    const installedTools = path.join(root, 'portable-tools');
    fs.mkdirSync(installedTools);
    for (const name of ['diagnose-config.cmd', 'diagnose-config.ps1', 'portable-i18n.ps1', 'portable-i18n.cjs', 'portable-utf8.ps1',
      'portable-utf8.cjs', 'portable-layout.ps1', 'portable-integrity.ps1', 'portable-profile-integrity.cjs',
      'start-portable.ps1', 'portable-environment.ps1', 'upgrade-dsh.ps1', 'portable-node-upgrade.ps1',
      'portable-upgrade-network.ps1', 'portable-proxy.ps1', 'repair-pnpm-store.ps1', 'portable-locks.cjs', 'dsh.cmd']) {
      fs.copyFileSync(path.join(tools, name), path.join(installedTools, name));
    }
    fs.cpSync(path.join(tools, 'locales'), path.join(installedTools, 'locales'), { recursive: true });
    const portableNode = path.join(root, 'runtime', 'node', 'node.exe');
    fs.mkdirSync(path.dirname(portableNode), { recursive: true });
    fs.copyFileSync(process.execPath, portableNode);
    put(path.join(root, 'runtime', 'node', 'npm.cmd'), '@exit /b 87\r\n');
    put(path.join(root, 'node_modules', '.bin', 'pnpm.cmd'), '@echo 11.7.0\r\n');
    put(path.join(root, 'node_modules', '.bin', 'dsh.cmd'), '@node "%~dp0capture.cjs" %*\r\n');
    put(path.join(root, 'node_modules', '.bin', 'capture.cjs'), 'require("node:fs").writeFileSync("booted.txt", JSON.stringify(process.argv.slice(2)));');
    put(path.join(root, 'package.json'), '{}');
    const powerShell = path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const call = (script, ...args) => {
      const result = spawnSync(powerShell, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(installedTools, script), ...args], {
        cwd: root, stdio: 'inherit', env: { ...process.env, DSH_PORTABLE_LANG: 'zh-CN' }, windowsHide: true, timeout: 15000,
      });
      assert.ifError(result.error);
      return result.status;
    };
    put(webPatch, Buffer.from('- id: fixture\n  config:\n    provider: 婃捣浜哄伐鏅鸿兘瀹為獙瀹?        apiKeyEnv: INTERN_AI_API_KEY\n'));
    assert.equal(call('diagnose-config.ps1', '-Action', 'Check', '-NonInteractive'), 1);
    assert.equal(call('start-portable.ps1', '-CheckOnly'), 1);
    assert.equal(call('upgrade-dsh.ps1', '-Yes'), 1);
    assert.ok(!fs.existsSync(path.join(root, 'booted.txt')));
    assert.ok(!fs.existsSync(path.join(root, 'logs')));
    assert.equal(call('diagnose-config.ps1', '-Action', 'Restore', '-Scope', 'web', '-BackupPath', backups.web, '-NonInteractive'), 0);
    assert.deepEqual(fs.readFileSync(webPatch), webBytes);
    assert.equal(call('diagnose-config.ps1', '-Action', 'Check', '-NonInteractive'), 0);

    for (const includeDotPatch of [false, true]) {
      if (includeDotPatch) {
        fs.unlinkSync(userPatch);
        put(userDotPatch, userBytes);
      }
      assert.equal(call('start-portable.ps1', '-NonInteractive', '-NoOpen', '-Port', '0'), 0);
      const expected = ['--profile', 'web'];
      if (includeDotPatch) expected.push('--patch', userDotPatch);
      expected.push('--host', '127.0.0.1', '--port', '0', '--no-open');
      assert.deepEqual(JSON.parse(fs.readFileSync(path.join(root, 'booted.txt'), 'utf8')), expected);
    }
    const reportPath = path.join(root, 'diagnostics.txt');
    put(path.join(installedTools, 'check-output.ps1'), [
      "$env:DSH_PORTABLE_LANG = 'en'",
      "& (Join-Path $PSScriptRoot 'diagnose-config.ps1') -Action Check -NonInteractive *> (Join-Path $PWD 'diagnostics.txt')",
      'exit $LASTEXITCODE',
    ].join('\r\n'));
    assert.equal(call('check-output.ps1'), 0);
    const dotted = fs.readFileSync(reportPath, 'utf16le');
    assert.match(dotted, /User patch \(dotfile\) \| Valid/);
    assert.doesNotMatch(dotted, /User patch \| Absent/);
    fs.unlinkSync(userDotPatch);
    assert.equal(call('check-output.ps1'), 0);
    assert.doesNotMatch(fs.readFileSync(reportPath, 'utf16le'), /User patch/);
  });

  await t.test('backs up and restores the dotted user patch independently', async t => {
    t.after(() => fs.rmSync(userDotPatch, { force: true }));
    put(userDotPatch, webBytes);
    const checked = await check();
    assert.deepEqual(get(checked, userDotPatch), row('user-dot', userDotPatch, 'ok'));
    const snapshot = await run(['backup', root]);
    const savedDot = snapshot.files.find(entry => entry.scope === 'user-dot').path;
    assert.equal(path.basename(savedDot), `.${patchName}`);
    assert.deepEqual(await run(['list', root, 'user-dot']), { ok: true, files: [row('user-dot', savedDot, 'ok')] });
    assert.equal((await restore('user', savedDot)).files[0].issue, 'BACKUP_SCOPE');
    put(userDotPatch, badUtf8);
    assert.equal(get(await check(), userDotPatch).issue, 'INVALID_UTF8');
    const restored = await restore('user-dot', savedDot);
    assert.equal(restored.ok, true);
    assert.deepEqual(fs.readFileSync(restored.savedCurrent), badUtf8);
    assert.deepEqual(fs.readFileSync(userDotPatch), webBytes);
    assert.deepEqual(fs.readFileSync(userPatch), userBytes);
  });

  await t.test('independently verifies DSH atomic writer options and lock behavior', async () => {
    const { withFileLock, writeFileAtomic } = await import(pathToFileURL(atomicPath).href);
    const directory = path.join(root, '独立原子写入');
    const file = path.join(directory, '配置.yml');
    const lock = `${file}.lock`;
    await writeFileAtomic(file, webBytes, { mode: 0o640, dirMode: 0o750 });
    if (process.platform !== 'win32') {
      assert.equal(fs.statSync(directory).mode & 0o777, 0o750 & ~process.umask());
      assert.equal(fs.statSync(file).mode & 0o777, 0o640 & ~process.umask());
    }
    await withFileLock(file, async () => {
      assert.equal(fs.readFileSync(lock, 'utf8'), `${process.pid}\n`);
      await assert.rejects(withFileLock(file, async () => assert.fail('entered held lock'), { waitMs: 0 }), /timed out/);
      await writeFileAtomic(file, userBytes, { mode: 0o600, dirMode: 0o700 });
      assert.deepEqual(fs.readFileSync(file), userBytes);
    });
    assert.deepEqual(fs.readdirSync(directory), [path.basename(file)]);
    if (process.platform !== 'win32') {
      assert.equal(fs.statSync(directory).mode & 0o777, 0o750 & ~process.umask());
      assert.equal(fs.statSync(file).mode & 0o777, 0o600 & ~process.umask());
    }
  });
});
