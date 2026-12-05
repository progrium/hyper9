// A machine's host Worker (design/web-executors.md): owns the machine's
// JavaScript objects (its WebSockets, MessagePorts, credentials requests,
// console, and OffscreenCanvas), does the ops on them, and paints the
// canvas, but never runs guest code. It starts the machine's executor
// Worker (executor.js), which runs h9.wasm, the kernel, and guest code,
// and passes the page's messages on. One machine per page-made Worker
// (design/epoch-0/browser-host.md); the page's side is createMachine in
// h9-web.js.
//
// Page to Worker: { type: 'start', argv, env, mounts, plan, tty, gfx } once
// (plan is a plan's text, design/plan-format.md, run with --plan), then
// { type: 'input', data }, { type: 'interrupt' } and { type: 'hangup' },
// and { type: 'put', path, data, mode } at any time, which adds a file to
// the first archive's tree (before start, once it's loaded).
// Worker to page: { type: 'output', fd, data }, { type: 'raw', on } and
// { type: 'exit', code } or { type: 'error', message }.
//
// With start's `credentials` set, the page has a credentials callback
// (design/epoch-0/credential-helpers.md, "Web host"): the Worker sends
// { type: 'cred', id, url, failed, helper } before each handshake h9
// makes, and the page answers { type: 'cred-reply', id, result } or
// { type: 'cred-reply', id, error }.
//
// Start's `ports` is an object from names to MessagePorts, and `serve` a
// list of ports to serve the machine on (design/epoch-0/port-streams.md); the
// page sends { type: 'add-port', name, port }, { type: 'remove-port',
// name }, and { type: 'serve', port } at any time.
//
// With a canvas (design/epoch-0/browser-gfx.md), start's gfx is { canvas,
// width, height }, the OffscreenCanvas and the screen's size, and the page
// sends { type: 'gfx', ev }, { type: 'gfx-paste', text } and
// { type: 'gfx-size', width, height }; the Worker sends { type: 'cursor',
// data } and { type: 'snarf', text }.
//
// To the executor this Worker sends { type: 'start', argv, env, mounts,
// plan, tty, conf } and { type: 'put', ... } (the tree WASI serves is the
// executor's), and the host side's replies and notes (h9-web.js's
// hostEndpoint); the executor sends { type: 'output', fd, data },
// { type: 'exit', code }, { type: 'error', message }, and its ops and
// requests.

import { GfxHost, MachineHost, Ports, canDrawInWorker, hostEndpoint } from './h9-web.js';

const post = (m, t) => self.postMessage(m, t);

// Console input, one read per request; `cancelled` ends a read early.
let chunks = [];
let ended = false;
let waiting = null;
const deliver = () => {
  if (!waiting) return;
  const w = waiting;
  if (chunks.length) {
    let c = chunks.shift();
    if (c.length > w.n) { chunks.unshift(c.subarray(w.n)); c = c.subarray(0, w.n); }
    waiting = null;
    w.res(c);
  } else if (ended) {
    waiting = null;
    w.res(null);
  }
};

// Signals: 1 interrupt, 2 hangup, 0 to stop the watcher.
const sigq = [];
let sigwait = null;
const raise = (n) => { if (sigwait) { const r = sigwait; sigwait = null; r(n); } else sigq.push(n); };

const host = {
  readStdin: (n) => new Promise((res) => { waiting = { n, res }; deliver(); }),
  cancelStdin: () => { if (waiting) { const w = waiting; waiting = null; w.res('cancelled'); } },
  waitSignal: () => (sigq.length ? Promise.resolve(sigq.shift()) : new Promise((res) => { sigwait = res; })),
  stopSignals: () => raise(0),
  setRaw: (on) => post({ type: 'raw', on }),
};

let gfx = null;

// The machine's ports (design/epoch-0/port-streams.md).
const ports = new Ports();
const portOp = (f) => { try { f(); } catch (e) { console.error(`h9: ${e.message}`); } };

// The page's answers to credentials requests, by id.
const credWaits = new Map();
let credNext = 1;
const askPage = (url, failed, helper) => new Promise((resolve, reject) => {
  const id = credNext++;
  credWaits.set(id, { resolve, reject });
  post({ type: 'cred', id, url, failed, helper });
});

// The executor Worker, once started, and puts that came before it.
let exec = null;
const puts = [];

function start({ argv, env = {}, mounts = [], plan = null, tty = false, gfx: canvas, credentials = false, ports: given = {}, serve = [], serving = false, serveNet = false }) {
  ports.serving = serving;
  ports.serveNet = serveNet;
  for (const [name, port] of Object.entries(given)) portOp(() => ports.add(name, port));
  for (const port of serve) ports.serve(port);
  if (canvas) {
    if (!canDrawInWorker()) throw new Error("this browser can't draw from a Worker");
    gfx = new GfxHost({ ...canvas, post });
  }
  exec = new Worker(new URL('executor.js', import.meta.url), { type: 'module' });
  const toExec = (m, t) => exec.postMessage(m, t);
  const mh = new MachineHost({ host, gfx, credentials: credentials ? askPage : undefined, ports, notify: toExec, log: (m) => console.log(m), gpuUrl: new URL('gpu/h9gpu-server.mjs', import.meta.url).href });
  const fromExec = hostEndpoint(mh, toExec);
  let over = false;
  const end = (m) => {
    if (over) return;
    over = true;
    ports.stop();
    post(m);
    exec.terminate();
  };
  exec.onmessage = ({ data: m }) => {
    if (fromExec(m)) return;
    switch (m.type) {
      case 'output': post(m, [m.data.buffer]); break;
      case 'exit': case 'error': end(m); break;
    }
  };
  exec.onerror = (e) => { e.preventDefault?.(); end({ type: 'error', message: `h9: executor: ${e.message ?? 'failed to start'}` }); };
  mh.start();
  const conf = { serving: (serving ? 1 : 0) | (serveNet ? 2 : 0), gfx: gfx ? { width: gfx.size[0], height: gfx.size[1] } : null };
  toExec({ type: 'start', argv, env, mounts, plan, tty, conf });
  for (const m of puts.splice(0)) toExec(m, [m.data]);
}

self.onmessage = ({ data: m }) => {
  switch (m.type) {
    case 'start':
      try { start(m); } catch (e) { post({ type: 'error', message: String(e?.stack ?? e) }); }
      break;
    case 'input':
      if (m.data === null) ended = true; else chunks.push(new Uint8Array(m.data));
      deliver();
      break;
    case 'put': if (exec) exec.postMessage(m, [m.data]); else puts.push(m); break;
    case 'cred-reply': {
      const w = credWaits.get(m.id);
      credWaits.delete(m.id);
      if (m.error != null) w?.reject(new Error(m.error)); else w?.resolve(m.result);
      break;
    }
    case 'add-port': portOp(() => ports.add(m.name, m.port)); break;
    case 'remove-port': ports.remove(m.name); break;
    case 'serve': ports.serve(m.port); break;
    case 'interrupt': raise(1); break;
    case 'hangup': raise(2); break;
    case 'gfx': gfx?.input(m.ev); break;
    case 'gfx-paste': gfx?.paste(m.text); break;
    case 'gfx-size': gfx?.resize(m.width, m.height); break;
  }
};
