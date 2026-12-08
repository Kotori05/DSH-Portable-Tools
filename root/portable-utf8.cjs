const fs = require('node:fs');
const { TextDecoder } = require('node:util');

function decodeUtf8(bytes) {
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch (cause) {
    const error = new RangeError('Invalid UTF-8', { cause });
    error.code = 'INVALID_UTF8';
    throw error;
  }
}

function readUtf8(file) {
  return decodeUtf8(fs.readFileSync(file));
}

function readJson(file) {
  return JSON.parse(readUtf8(file));
}

module.exports = { decodeUtf8, readUtf8, readJson };
