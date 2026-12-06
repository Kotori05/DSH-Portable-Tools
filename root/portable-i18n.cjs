const language = process.env.DSH_PORTABLE_LANG?.toLowerCase();
let messages;
if (language === 'zh' || language === 'zh-cn') {
  try {
    messages = require('./locales/zh-CN-node.json');
  } catch (error) {
    // Keep the helpers usable if a copied catalog is missing or malformed.
    if (error.code !== 'MODULE_NOT_FOUND' && !(error instanceof SyntaxError)) throw error;
  }
}

function portableText(english, values = {}) {
  const translation = messages && Object.hasOwn(messages, english) ? messages[english] : undefined;
  const template = typeof translation === 'string' ? translation : english;
  return template.replace(/\{([a-zA-Z]\w*)\}/g, (placeholder, name) =>
    Object.hasOwn(values, name) ? String(values[name]) : placeholder);
}

module.exports = portableText;
