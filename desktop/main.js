const { app, BrowserWindow, desktopCapturer, session, shell } = require('electron');
const { spawn, spawnSync } = require('child_process');
const http = require('http');
const os = require('os');
const path = require('path');
const fs = require('fs');

const rawPort = process.env.STUDIOREC_PORT;
const parsedPort = rawPort === undefined || rawPort === '' ? 8765 : Number(rawPort);
if (!Number.isInteger(parsedPort) || parsedPort < 1024 || parsedPort > 65535) {
  throw new RangeError(`Invalid STUDIOREC_PORT: ${rawPort} (must be an integer in 1024..65535)`);
}
const PORT = parsedPort;
const SERVER_URL = `http://127.0.0.1:${PORT}`;
let pyProc = null;
let backendExited = false;
let mainWindow = null;

function resolvePython() {
  const home = os.homedir();
  const isWin = process.platform === 'win32';
  const venvPy = isWin
    ? path.join(home, '.studiorec', 'venv', 'Scripts', 'python.exe')
    : path.join(home, '.studiorec', 'venv', 'bin', 'python3');
  if (fs.existsSync(venvPy)) return venvPy;
  return isWin ? 'python' : 'python3';
}

function resolveStudioWebScript() {
  // The engine bundled with this build always matches the shell; a copy in ~/.studiorec is only a
  // fallback, otherwise an old installed engine would shadow every update.
  const candidates = [
    process.resourcesPath ? path.join(process.resourcesPath, 'engine', 'studio_web.py') : null,
    path.join(__dirname, '..', 'engine', 'studio_web.py'),
    path.join(os.homedir(), '.studiorec', 'engine', 'studio_web.py'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  return candidates[candidates.length - 1];
}

function startBackend() {
  if (pyProc) return;
  backendExited = false;
  const py = resolvePython();
  const script = resolveStudioWebScript();
  const env = { ...process.env, PYTHONUNBUFFERED: '1' };
  const proc = spawn(py, [script, '--port', String(PORT)], { env, stdio: 'pipe' });
  pyProc = proc;
  proc.stdout.on('data', (d) => process.stdout.write(`[StudioRec] ${d}`));
  proc.stderr.on('data', (d) => process.stderr.write(`[StudioRec] ${d}`));
  proc.on('error', (err) => {
    process.stderr.write(`[StudioRec] Failed to start backend: ${err.message}\n`);
    if (pyProc === proc) pyProc = null;
    backendExited = true;
  });
  proc.on('exit', () => {
    if (pyProc === proc) pyProc = null;
    backendExited = true;
  });
}

function stopBackend() {
  const proc = pyProc;
  pyProc = null;
  if (!proc) return;
  try {
    if (process.platform === 'win32' && proc.pid) {
      // TerminateProcess cannot be handled by Python: take the whole tree down so a running
      // render does not keep ffmpeg alive after the window is closed.
      spawnSync('taskkill', ['/PID', String(proc.pid), '/T', '/F'], { stdio: 'ignore', timeout: 10000 });
    } else {
      proc.kill('SIGTERM'); // studio_web cancels its running jobs on SIGTERM
    }
  } catch {}
}

function waitForServer(timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  return new Promise((resolve) => {
    const retryOrFail = () => {
      if (!backendExited && Date.now() < deadline) {
        setTimeout(tick, 250);
      } else {
        resolve(false);
      }
    };
    const tick = () => {
      const req = http.get(`${SERVER_URL}/api/health`, (res) => {
        const chunks = [];
        res.on('data', (chunk) => chunks.push(chunk));
        res.on('end', () => {
          if (res.statusCode === 200) {
            try {
              const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
              if (body && body.ok === true) return resolve(true);
            } catch {}
          }
          retryOrFail();
        });
      });
      req.setTimeout(2000, () => req.destroy());
      req.on('error', retryOrFail);
    };
    tick();
  });
}

async function createWindow() {
  mainWindow = new BrowserWindow({
    width: 1440,
    height: 900,
    minWidth: 1120,
    minHeight: 720,
    backgroundColor: '#0b0c12',
    title: 'StudioRec',
    titleBarStyle: process.platform === 'darwin' ? 'hiddenInset' : 'default',
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
    },
  });

  mainWindow.on('closed', () => {
    mainWindow = null;
  });

  mainWindow.webContents.setWindowOpenHandler(({ url }) => {
    try {
      const parsed = new globalThis.URL(url);
      if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
        shell.openExternal(url);
      }
    } catch {}
    return { action: 'deny' };
  });

  mainWindow.webContents.on('will-navigate', (event, targetUrl) => {
    try {
      const parsed = new globalThis.URL(targetUrl);
      if (parsed.origin !== SERVER_URL) {
        event.preventDefault();
      }
    } catch {
      event.preventDefault();
    }
  });

  const ready = await waitForServer();
  if (!mainWindow || mainWindow.isDestroyed()) return;
  if (!ready) {
    const errorHtml = `<!DOCTYPE html><html><head><meta charset="utf-8"><title>StudioRec</title></head>
      <body style="margin:0;height:100vh;display:grid;place-items:center;background:#0b0c12;color:#f3f6fc;font-family:system-ui,sans-serif;text-align:center;">
        <div style="max-width:460px;padding:24px;">
          <h2 style="margin:0 0 10px;">StudioRec backend failed to start</h2>
          <p style="color:#8b95ad;margin:0;">Could not reach StudioRec on port ${PORT}. Ensure Python and StudioRec dependencies are installed, then reopen the app.</p>
        </div>
      </body></html>`;
    await mainWindow.loadURL(`data:text/html;charset=utf-8,${encodeURIComponent(errorHtml)}`);
    return;
  }
  await mainWindow.loadURL(SERVER_URL);
}

const OWN_ORIGINS = new Set([SERVER_URL]);

function originOf(value) {
  try {
    return new globalThis.URL(value).origin;
  } catch {
    return '';
  }
}

const gotLock = app.requestSingleInstanceLock();
if (!gotLock) {
  // A second copy would fight the first one for the port and kill its backend on exit.
  app.quit();
} else {
  app.on('second-instance', () => {
    if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.focus();
    }
  });
}

app.whenReady().then(async () => {
  if (!gotLock) return; // quitting: do not start a second backend
  // Only the StudioRec page may use the camera, microphone, screen capture or clipboard.
  const allowed = new Set(['media', 'display-capture', 'clipboard-sanitized-write', 'fullscreen']);
  session.defaultSession.setPermissionRequestHandler((contents, permission, callback, details) => {
    const origin = originOf((details && details.requestingUrl) || contents.getURL());
    callback(OWN_ORIGINS.has(origin) && allowed.has(permission));
  });
  session.defaultSession.setPermissionCheckHandler((contents, permission, requestingOrigin) =>
    OWN_ORIGINS.has(originOf(requestingOrigin)) && allowed.has(permission));
  session.defaultSession.setDisplayMediaRequestHandler(async (req, callback) => {
    let origin = '';
    try {
      if (req && typeof req.securityOrigin === 'string' && req.securityOrigin) {
        origin = new globalThis.URL(req.securityOrigin).origin;
      } else if (req && req.frame && typeof req.frame.url === 'string' && req.frame.url) {
        origin = new globalThis.URL(req.frame.url).origin;
      }
    } catch {
      origin = '';
    }
    if (origin !== SERVER_URL) {
      return callback({});
    }
    try {
      const sources = await desktopCapturer.getSources({ types: ['screen', 'window'] });
      if (!sources.length) return callback({});
      // System-audio loopback only exists on Windows; elsewhere the request would be rejected.
      const reply = { video: sources[0] };
      if (process.platform === 'win32') reply.audio = 'loopback';
      callback(reply);
    } catch {
      callback({});
    }
  });

  startBackend();
  await createWindow();
  app.on('activate', async () => {
    if (!pyProc) startBackend();
    if (BrowserWindow.getAllWindows().length === 0) await createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') {
    stopBackend();
    app.quit();
  }
});

app.on('before-quit', () => {
  stopBackend();
});
