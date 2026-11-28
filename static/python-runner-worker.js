importScripts('vendor/skulpt.min.js', 'vendor/skulpt-stdlib.js');

const MAX_OUTPUT_LENGTH = 20_000;
const MAX_COMPILER_LIBRARIES = 10;
const MAX_COMPILER_LIBRARY_SIZE = 100_000;
const MAX_COMPILER_LIBRARIES_SIZE = 500_000;
const MODULE_NAME_PATTERN = /^[A-Za-z_][A-Za-z0-9_]*$/;
const BLOCKED_MODULE_PATH = /^src\/lib\/(?:antigravity\.py|cgi(?:tb)?\.py|ftplib\.py|httplib\.py|imaplib\.py|poplib\.py|smtplib\.py|socket\.py|ssl\.py|telnetlib\.py|urllib(?:\/.*|2\.py)|webbrowser(?:\.js|\.py)|xmlrpc(?:\/.*|\.py))$/;

function validateLibraries(libraries) {
  if (!libraries || typeof libraries !== 'object' || Array.isArray(libraries)) {
    throw new Error('Некорректный список сторонних библиотек.');
  }
  const entries = Object.entries(libraries);
  if (entries.length > MAX_COMPILER_LIBRARIES) {
    throw new Error(`Можно добавить не более ${MAX_COMPILER_LIBRARIES} библиотек.`);
  }
  const files = Sk.builtinFiles && Sk.builtinFiles.files;
  const builtinPaths = Object.keys(files || {});
  let totalSize = 0;
  for (const [name, source] of entries) {
    if (!MODULE_NAME_PATTERN.test(name) || ['__proto__', 'constructor', 'prototype'].includes(name)) {
      throw new Error(`Недопустимое имя стороннего модуля: ${name}`);
    }
    if (typeof source !== 'string' || !source.trim()) {
      throw new Error(`Файл ${name}.py пустой или имеет неподдерживаемый формат.`);
    }
    const size = new TextEncoder().encode(source).byteLength;
    if (size > MAX_COMPILER_LIBRARY_SIZE) {
      throw new Error(`Файл ${name}.py превышает лимит 100 КБ.`);
    }
    totalSize += size;
    const modulePath = `src/lib/${name}`;
    if (builtinPaths.some((path) => (
      path === `${modulePath}.py`
      || path === `${modulePath}.js`
      || path.startsWith(`${modulePath}/`)
      || path === `src/builtin/${name}.js`
    ))) {
      throw new Error(`Имя ${name} уже занято встроенным модулем.`);
    }
  }
  if (totalSize > MAX_COMPILER_LIBRARIES_SIZE) {
    throw new Error('Общий размер библиотек не должен превышать 500 КБ.');
  }
  return libraries;
}

function readBuiltinModule(path, libraries) {
  if (BLOCKED_MODULE_PATH.test(path)) {
    throw new Error('Этот модуль недоступен в локальном компиляторе.');
  }
  const files = Sk.builtinFiles && Sk.builtinFiles.files;
  if (files && Object.prototype.hasOwnProperty.call(files, path)) {
    return files[path];
  }
  const uploadedModule = /^src\/lib\/([A-Za-z_][A-Za-z0-9_]*)\.py$/.exec(path);
  if (uploadedModule && Object.prototype.hasOwnProperty.call(libraries, uploadedModule[1])) {
    return libraries[uploadedModule[1]];
  }
  throw new Error(`Модуль недоступен: ${path}`);
}

self.addEventListener('message', async (event) => {
  let output = '';
  try {
    if (!event.data || typeof event.data.code !== 'string') {
      throw new Error('Не получен исходный код Python.');
    }
    const libraries = validateLibraries(event.data.libraries || {});
    Sk.configure({
      __future__: Sk.python3,
      execLimit: 2500,
      yieldLimit: 100,
      output(text) {
        if (output.length + text.length > MAX_OUTPUT_LENGTH) {
          throw new Error('Вывод превышает лимит 20 000 символов.');
        }
        output += text;
      },
      read: (path) => readBuiltinModule(path, libraries),
    });
    await Sk.misceval.asyncToPromise(() => (
      Sk.importMainWithBody('<stdin>', false, event.data.code, true)
    ));
    self.postMessage({ output });
  } catch (error) {
    self.postMessage({ output, error: String(error) });
  }
});
