const { contextBridge } = require('electron');

contextBridge.exposeInMainWorld('studiorecDesktop', {
  platform: process.platform,
  isElectron: true,
});
