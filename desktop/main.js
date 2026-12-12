const { app, BrowserWindow, desktopCapturer, session, shell } = require('electron');
const { spawn } = require('child_process');
const http = require('http');
const os = require('os');
const path = require('path');
const fs = require('fs');

const PORT = Number(process.env.STUDIOREC_PORT || 8765);
const URL = `http://127.0.0.1:${PORT}`;
let pyProc = null;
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
  const candidates = [
    path.join(os.homedir(), '.studiorec', 'engine', 'studio_web.py'),
    path.join(process.resourcesPath || '', 'engine', 'studio_web.py'),
    path.join(__dirname, '..', 'engine', 'studio_web.py'),
  ];
  for (const c of candidates) {
    if (c && fs.existsSync(c)) return c;
  }
  return candidates[candidates.length - 1];
}

function startBackend() {
  const py = resolvePython();
  const script = resolveStudioWebScript();
  const env = { ...process.env, PYTHONUNBUFFERED: '1' };
  pyProc = spawn(py, [script, '--port', String(PORT)], { env, stdio: 'pipe' });
  pyProc.stdout.on('data', (d) => process.stdout.write(`[StudioRec] ${d}`));
  pyProc.stderr.on('data', (d) => process.stderr.write(`[StudioRec] ${d}`));
  pyProc.on('exit', () => { pyProc = null; });
}

function waitForServer(timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  return new Promise((resolve) => {
    const tick = () => {
      const req = http.get(`${URL}/api/health`, (res) => {
        res.resume();
        if (res.statusCode === 200) return resolve(true);
        if (Date.now() < deadline) setTimeout(tick, 250);
        else resolve(false);
      });
      req.on('error', () => {
        if (Date.now() < deadline) setTimeout(tick, 250);
        else resolve(false);
      });
    };
    tick();
  });
}

async function createWindow() {
  session.defaultSession.setDisplayMediaRequestHandler(async (_req, callback) => {
    try {
      const sources = await desktopCapturer.getSources({ types: ['screen', 'window'] });
      callback({ video: sources[0], audio: 'loopback' });
    } catch {
      callback({});
    }
  });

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
    },
  });

  mainWindow.webContents.setWindowOpenHandler(({ url }) => {
    shell.openExternal(url);
    return { action: 'deny' };
  });

  await waitForServer();
  await mainWindow.loadURL(URL);
}

app.whenReady().then(async () => {
  startBackend();
  await createWindow();
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (pyProc) pyProc.kill();
  if (process.platform !== 'darwin') app.quit();
});

app.on('before-quit', () => {
  if (pyProc) pyProc.kill();
});
