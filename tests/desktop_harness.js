// Loads desktop/main.js against stub electron/child_process/http modules and reports what it did.
// Usage: node desktop_harness.js <scenario>   (prints one JSON object)
const Module = require('module');
const path = require('path');
const { EventEmitter } = require('events');

const scenario = process.argv[2];
const log = { spawned: [], quit: false, killed: [], spawnSync: [], loaded: [], permissions: {}, displayMedia: null };
const handlers = {};
let lock = scenario !== 'second-instance';
const SERVER = 'http://127.0.0.1:8765';

function fakeProc() {
  const p = new EventEmitter();
  p.stdout = new EventEmitter();
  p.stderr = new EventEmitter();
  p.pid = 4242;
  p.kill = (sig) => log.killed.push(sig || 'default');
  return p;
}

const stubs = {
  electron: {
    app: {
      requestSingleInstanceLock: () => lock,
      quit: () => { log.quit = true; },
      whenReady: () => ({ then: (fn) => { handlers.ready = fn; } }),
      on: (name, fn) => { handlers[name] = fn; },
    },
    BrowserWindow: class {
      constructor() {
        this.webContents = { setWindowOpenHandler() {}, on() {}, getURL: () => SERVER + '/' };
      }
      static getAllWindows() { return []; }
      on() {}
      isDestroyed() { return false; }
      loadURL(url) { log.loaded.push(url.slice(0, 30)); return Promise.resolve(); }
    },
    desktopCapturer: { getSources: async () => [{ id: 'screen:0' }] },
    session: {
      defaultSession: {
        setPermissionRequestHandler: (fn) => { handlers.permission = fn; },
        setPermissionCheckHandler: (fn) => { handlers.permissionCheck = fn; },
        setDisplayMediaRequestHandler: (fn) => { handlers.display = fn; },
      },
    },
    shell: { openExternal() {} },
  },
  child_process: {
    spawn: (cmd, args) => { log.spawned.push([cmd, args]); const p = fakeProc(); handlers.proc = p; return p; },
    spawnSync: (cmd, args) => { log.spawnSync.push([cmd, args]); return { status: 0 }; },
  },
  http: {
    get: (url, cb) => {
      const req = new EventEmitter();
      req.setTimeout = () => {};
      req.destroy = () => {};
      setImmediate(() => {
        const res = new EventEmitter();
        res.statusCode = 200;
        cb(res);
        res.emit('data', Buffer.from('{"ok":true}'));
        res.emit('end');
      });
      return req;
    },
  },
};

const original = Module._load;
Module._load = function (request, ...rest) {
  return Object.prototype.hasOwnProperty.call(stubs, request) ? stubs[request] : original.call(this, request, ...rest);
};

(async () => {
  try {
    require(path.join(__dirname, '..', 'desktop', 'main.js'));
  } catch (err) {
    console.log(JSON.stringify({ threw: err.constructor.name, message: err.message }));
    return;
  }
  if (handlers.ready) await handlers.ready();
  const ask = (origin, permission) => new Promise((resolve) =>
    handlers.permission({ getURL: () => origin }, permission, resolve, { requestingUrl: origin }));
  if (handlers.permission) {
    for (const [origin, permission] of [[SERVER, 'media'], [SERVER, 'display-capture'], [SERVER, 'geolocation'],
                                         ['https://evil.example', 'media'], ['http://127.0.0.1:9999', 'media']]) {
      log.permissions[`${origin} ${permission}`] = await ask(origin, permission);
    }
    log.permissionCheck = handlers.permissionCheck({}, 'media', 'https://evil.example');
  }
  if (handlers.display) {
    for (const origin of [SERVER, 'https://evil.example']) {
      await new Promise((resolve) => handlers.display({ securityOrigin: origin }, (r) => {
        (log.displayMedia = log.displayMedia || {})[origin] = Object.keys(r).sort();
        resolve();
      }));
    }
  }
  if (handlers['before-quit']) handlers['before-quit']();
  console.log(JSON.stringify(log));
})();
