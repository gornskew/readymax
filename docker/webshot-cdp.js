// Copyright © 2026 Gornskew Enterprises
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.  Distributed WITHOUT
// ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

// webshot-cdp.js -- the headless browser the webshot tools share: find a
// browser, start it on a throwaway profile, and speak the DevTools
// protocol to its page.  webshot, webshot-clip and weblook are thin
// callers of this; a new page tool should be one too, rather than a
// fresh copy of the launch code (the fleet grew a dozen such copies, and
// most of them kept the --window-size bug webshot fixed on 2026-08-15).
//
//   const { launch } = require('./webshot-cdp.js');
//   const b = await launch({ width: 1440, height: 900, extra: [] });
//   await b.viewport({ width: 1440, height: 900, mobile: false });
//   await b.navigate(url);
//   const png = await b.screenshot();
//   await b.close();
//
// No dependencies beyond Node 22+ (global fetch and WebSocket).

const { spawn, execSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// An error carrying the exit code a command-line caller should end with.
const exitWith = (code, message) => Object.assign(new Error(message), { code });

// $WEBSHOT_BROWSER if set, else chromium (gui images), else
// chrome-headless-shell (default images, or `skewed-install
// headless-shell`).  headless-shell needs --enable-unsafe-swiftshader for
// software WebGL (x3dom and X_ITE viewports).
function resolveBrowser() {
  const which = (bin) => {
    try { execSync(`command -v ${bin}`, { shell: '/bin/bash', stdio: 'pipe' }); return true; }
    catch { return false; }
  };
  const bin = process.env.WEBSHOT_BROWSER
    || (which('chromium') ? 'chromium'
        : which('chrome-headless-shell') ? 'chrome-headless-shell' : null);
  if (!bin) throw exitWith(4, 'no browser found; run: skewed-install headless-shell');
  const headlessShell = /headless[-_]shell/.test(bin);
  return { bin, flags: headlessShell
           ? ['--headless', '--disable-gpu', '--enable-unsafe-swiftshader']
           : ['--headless=new'] };
}

// Start a browser and attach to its page.  Every launch gets its own
// profile directory and no disk cache, so nothing -- a cookie, a stored
// key, a stale stylesheet -- carries from one run to the next.  Port 0
// lets the browser pick a free DevTools port and report it in
// DevToolsActivePort: a guessed port can collide with a concurrent run
// and attach to the WRONG browser.
async function launch({ width = 1440, height = 900, extra = [], sandbox = false, tag = 'webshot' } = {}) {
  const { bin, flags } = resolveBrowser();
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), `chrome-${tag}-`));
  const chrome = spawn(bin, [
    ...flags, ...(sandbox ? [] : ['--no-sandbox']), '--hide-scrollbars',
    '--remote-debugging-port=0',
    `--window-size=${width},${height}`,
    '--disk-cache-dir=/dev/null', `--user-data-dir=${profile}`,
    ...extra, 'about:blank',
  ], { stdio: 'ignore' });
  let launchError = null;
  chrome.on('error', (e) => { launchError = e; });

  const cleanup = () => {
    try { chrome.kill('SIGKILL'); } catch { /* already gone */ }
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch { /* best effort */ }
  };

  try {
    let port = 0;
    for (let i = 0; i < 100 && !port; i++) {
      if (launchError) throw exitWith(4, `failed to launch ${bin}: ${launchError.message}`);
      try {
        const [p] = fs.readFileSync(`${profile}/DevToolsActivePort`, 'utf8').split('\n');
        if (p && Number(p) > 0) port = Number(p);
      } catch { /* not written yet */ }
      if (!port) await sleep(100);
    }
    if (!port) throw new Error('browser never reported a DevTools port (did it fail to start?)');

    let targets = [];
    for (let i = 0; i < 50; i++) {
      try {
        targets = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
        if (targets.some((t) => t.type === 'page')) break;
      } catch { /* not accepting connections yet */ }
      await sleep(200);
    }
    const page = targets.find((t) => t.type === 'page');
    if (!page) throw new Error('browser exposed no DevTools page');

    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((res, rej) => {
      ws.onopen = res;
      ws.onerror = () => rej(new Error('DevTools websocket failed'));
    });
    return attach(ws, cleanup);
  } catch (e) {
    cleanup();
    throw e;
  }
}

// The protocol over one page's websocket: send a command and await its
// answer, hear events (every method name is also kept in order, for the
// simple callers that only ask "has the load event fired?").
function attach(ws, cleanup) {
  let id = 0;
  const pending = new Map();
  const listeners = new Map();
  const events = [];
  ws.onmessage = (m) => {
    const msg = JSON.parse(m.data);
    if (msg.id && pending.has(msg.id)) {
      pending.get(msg.id)(msg);
      pending.delete(msg.id);
    } else if (msg.method) {
      events.push(msg.method);
      for (const fn of listeners.get(msg.method) || []) {
        try { fn(msg.params || {}); } catch { /* a listener's fault is its own */ }
      }
    }
  };
  ws.onclose = () => {
    for (const resolve of pending.values()) resolve({ error: { message: 'DevTools connection closed' } });
    pending.clear();
  };

  const send = (method, params = {}) => new Promise((res) => {
    if (ws.readyState !== WebSocket.OPEN) { res({ error: { message: 'DevTools connection closed' } }); return; }
    pending.set(++id, res);
    ws.send(JSON.stringify({ id, method, params }));
  });
  const on = (method, fn) => {
    if (!listeners.has(method)) listeners.set(method, []);
    listeners.get(method).push(fn);
  };

  const b = {
    send, on, events,

    // Before navigate: the first layout must already see the real width,
    // or media queries resolve against the default and never re-evaluate
    // for rules that only run at load time.
    async viewport({ width, height, scale = 1, mobile = false }) {
      await send('Emulation.setDeviceMetricsOverride',
                 { width, height, deviceScaleFactor: scale, mobile });
      if (mobile) await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 1 });
    },

    // Navigate and wait for the load event (at most WAIT ms).  True when
    // it fired.
    async navigate(url, wait = 20000) {
      const before = events.length;
      await send('Page.navigate', { url });
      for (let t = 0; t < wait; t += 100) {
        if (events.indexOf('Page.loadEventFired', before) >= 0) return true;
        await sleep(100);
      }
      return false;
    },

    // An expression's value in the page (awaiting a promise), or null.
    async evaluate(expression) {
      const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
      return r.result && r.result.result ? r.result.result.value : null;
    },

    // A PNG of the viewport, or of CLIP ({x, y, width, height} in
    // document coordinates), as a Buffer.
    async screenshot(clip) {
      const shot = await send('Page.captureScreenshot', clip
        ? { format: 'png', clip: { ...clip, scale: 1 }, captureBeyondViewport: true }
        : { format: 'png' });
      if (!shot.result || !shot.result.data) throw new Error('capture returned no image data');
      return Buffer.from(shot.result.data, 'base64');
    },

    async close() {
      try { await Promise.race([send('Browser.close'), sleep(1500)]); } catch { /* going anyway */ }
      try { ws.close(); } catch { /* gone */ }
      cleanup();
    },
  };
  return b;
}

// Our own flags out of an argument list, the rest kept in order, so a
// command's documented contract -- positionals, then arbitrary browser
// flags such as --host-resolver-rules -- keeps working.
function ownFlags(argv, defaults) {
  const opts = { mobile: false, viewport: true, settle: defaults.settle, scale: 1 };
  const rest = [];
  for (const arg of argv) {
    if (arg === '--mobile') opts.mobile = true;
    else if (arg === '--no-viewport') opts.viewport = false;
    else if (arg.startsWith('--settle=')) opts.settle = Number(arg.slice('--settle='.length));
    else if (arg.startsWith('--scale=')) opts.scale = Number(arg.slice('--scale='.length));
    else rest.push(arg);
  }
  return { opts, rest };
}

module.exports = { sleep, exitWith, resolveBrowser, launch, ownFlags };
