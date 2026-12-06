const { createWriteStream } = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const { Transform } = require('node:stream');
const { pipeline } = require('node:stream/promises');
const text = require('./portable-i18n.cjs');

const npmRequire = createRequire(path.join(path.dirname(process.execPath), 'node_modules', 'npm', 'package.json'));
const fetch = npmRequire('make-fetch-happen');
const hosts = new Set(['api.github.com', 'github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com']);

function requestOptions(url, mode, signal) {
  const options = {
    headers: { 'User-Agent': 'DSH-Portable-Updater/1.0' }, signal,
    redirect: 'manual', retry: 0, cache: 'no-store',
  };
  const bypass = (process.env.NO_PROXY || '').split(',').map(value => value.trim().toLowerCase().replace(/^\./, ''));
  if (mode === 'Direct' || bypass.some(host => host === '*' || url.hostname === host || url.hostname.endsWith(`.${host}`))) {
    options.agent = false;
  } else {
    options.proxy = process.env.NPM_CONFIG_HTTPS_PROXY || process.env.HTTPS_PROXY || process.env.ALL_PROXY ||
      process.env.NPM_CONFIG_PROXY || process.env.HTTP_PROXY || process.env.PORTABLE_GIT_SYSTEM_PROXY;
    options.noProxy = process.env.NO_PROXY;
  }
  return options;
}

async function download(url, outFile, mode, timeoutSeconds) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutSeconds * 1000);
  try {
    let response;
    for (let redirects = 0; ; redirects++) {
      if (url.protocol !== 'https:' || url.port || url.username || url.password || !hosts.has(url.hostname)) {
        throw new Error(text('The download URL is outside the allowed GitHub HTTPS endpoints.'));
      }
      response = await fetch(url.href, requestOptions(url, mode, controller.signal));
      const location = response.headers.get('location');
      if (![301, 302, 303, 307, 308].includes(response.status) || !location) break;
      response.body?.destroy();
      if (redirects === 3) throw new Error(text('Too many GitHub download redirects.'));
      url = new URL(location, url);
    }
    if (!response.ok) {
      response.body?.destroy();
      throw new Error(text('GitHub returned HTTP {status}.', { status: response.status }));
    }
    if (!outFile) {
      process.stdout.write(await response.text());
      return;
    }
    let received = 0;
    let lastReport = Date.now();
    const progress = new Transform({
      transform(chunk, _encoding, done) {
        received += chunk.length;
        if (Date.now() - lastReport >= 2000) {
          console.log(`[GIT] ${text('{size} MiB downloaded.', { size: (received / 1048576).toFixed(1) })}`);
          lastReport = Date.now();
        }
        done(null, chunk);
      },
    });
    await pipeline(response.body, progress, createWriteStream(outFile, { flags: 'wx' }), { signal: controller.signal });
    console.log(`[GIT] ${text('{size} MiB downloaded.', { size: (received / 1048576).toFixed(1) })}`);
  } catch (error) {
    // Some redirected asset URLs carry signed query parameters. Log a code or HTTP status only.
    if (controller.signal.aborted) throw new Error(text('GitHub request timed out after {seconds} seconds.', { seconds: timeoutSeconds }));
    if (error.code) throw new Error(text('GitHub request failed ({code}).', { code: error.code }));
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

const [url, outFile, mode, timeout] = process.argv.slice(2);
download(new URL(url), outFile === '-' ? undefined : outFile, mode, Number(timeout)).catch(error => {
  console.error(`[GIT] ${error.message}`);
  process.exitCode = 1;
});
