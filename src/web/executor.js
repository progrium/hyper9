// A machine's executor Worker (design/web-executors.md), started by its
// host Worker (worker.js): instantiates h9.wasm and runs its executor
// loop, the kernel, and guest code. It holds the tree WASI serves (the
// archives, fetched here) and h9's JIT, and asks the host Worker for
// everything else through ops and requests (h9-web.js's HostLink).
//
// Host Worker to executor: { type: 'start', argv, env, mounts, plan, tty,
// conf } once, { type: 'put', path, data, mode } at any time, and the
// host side's replies and notes. Executor to host Worker:
// { type: 'output', fd, data }, then { type: 'exit', code } or
// { type: 'error', message }, and its ops and requests.

import { run, Panic, HostLink, mountFlag, mapPlanArchives } from './h9-web.js';
import { parseRoot, putNode, wasiImports } from './wasi-mem.js';

const post = (m, t) => self.postMessage(m, t);
const link = new HostLink(post);

// The tree WASI serves, once loaded, and puts that came before it, which
// go under the first archive's directory, putAt.
let tree = null;
let putAt = '';
const puts = [];
const put = ({ path, data, mode }) => {
  try {
    putNode(tree, `${putAt}/${path.replace(/^\/+/, '')}`, mode, new Uint8Array(data));
  } catch (e) {
    console.error(`h9: put ${path}: ${e.message}`);
  }
};

async function start({ argv, env = {}, mounts = [], plan = null, tty = false, conf }) {
  const fetchBytes = async (url) => {
    // Revalidated, not taken from the HTTP cache unchecked: GitHub Pages
    // lets browsers cache for 10 minutes, and a stale h9.wasm with a new
    // page or archive fails in confusing ways.
    const r = await fetch(url, { cache: 'no-cache' });
    if (!r.ok) throw new Error(`${url}: ${r.status} ${r.statusText}`);
    return new Uint8Array(await r.arrayBuffer());
  };
  // Each archive is unpacked into the tree WASI serves, under /.mnt/N, and
  // mounted from there as a --dir (design/epoch-0/mounts.md), so archives on one
  // destination stack as the CLI's do.
  const archives = mounts.map((m, i) => ({ m, at: `/.mnt/${i}` })).filter(({ m }) => m.kind === 'archive');
  // A plan's archive lines (design/plan-format.md), fetched as the
  // mounts' archives are, become dir lines on their trees.
  if (plan != null) {
    plan = mapPlanArchives(plan, (src, i) => {
      archives.push({ m: { kind: 'archive', src }, at: `/.mnt/${i}` });
      return `/.mnt/${i}`;
    }, 'dir');
  }
  const [h9, ...bytes] = await Promise.all([
    fetchBytes(new URL('h9.wasm', import.meta.url)),
    ...archives.map(({ m }) => fetchBytes(m.src)),
  ]);
  tree = parseRoot(new TextEncoder().encode('h9root1\n'));
  bytes.forEach((a, i) => parseRoot(a, tree, archives[i].at));
  putAt = archives.length ? archives[0].at : '';
  puts.splice(0).forEach(put);
  const flags = mounts.map((m, i) => mountFlag(m, m.kind === 'archive' ? `/.mnt/${i}` : m.src));
  if (plan != null) {
    putNode(tree, '/.plan', 0o100644, new TextEncoder().encode(plan));
    flags.push('--plan', '/.plan');
  }
  return run({
    h9,
    wasi: (memory) => wasiImports({
      memory,
      root: tree,
      args: ['h9', ...flags, ...argv],
      env: { PWD: '/', ...env },
      write: (fd, data) => post({ type: 'output', fd, data }, [data.buffer]),
      tty,
    }),
    link,
    conf,
    log: (m) => console.log(m),
  });
}

self.onmessage = ({ data: m }) => {
  if (link.receive(m)) return;
  switch (m.type) {
    case 'start':
      start(m).then(
        (code) => post({ type: 'exit', code }),
        (e) => post({ type: 'error', message: e instanceof Panic ? `h9: panic: ${e.message}` : String(e?.stack ?? e) }),
      );
      break;
    case 'put': if (tree) put(m); else puts.push(m); break;
  }
};
