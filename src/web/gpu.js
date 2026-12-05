// The GPU device on the web host (design/gpu-web.md). `#G`'s backend in
// h9.wasm (src/gpu/web/backend.c) hands each connection's Dawn Wire
// frames to the machine's host side, where GpuHost runs Dawn's wire
// server, built with Emscripten against emdawnwebgpu
// (src/gpu/web/server.cpp, gpu/h9gpu-server.mjs), on the browser's
// WebGPU. The guest's commands replay onto navigator.gpu there, and the
// server's return frames come back to the executor as notes.
//
// Executor to host side: the op gpu_info, and the requests gpu_open,
// gpu_inject, gpu_frame, and gpu_close, which don't wait. Host side to
// executor: { type: 'gpu', id, frames, acked, pending, lost }, after
// every frame and every callback that serialized something: the return
// frames, how many of the executor's frames have been handled, how many
// browser calls are still outstanding, and why the connection was lost.

/**
 * The host side's GPU server: one Emscripten module, loaded on the
 * first connection, with a WireServer per connection. `url` is
 * h9gpu-server.mjs's, and `notify` sends the executor its notes.
 */
export class GpuHost {
  constructor({ url, notify, log = console.error }) {
    this.url = url;
    this.notify = notify;
    this.log = log;
    this.mod = null;
    this.loading = null;
    this.conns = new Map(); // id -> { ptr, out, acked, ops, dead }
  }

  /**
   * gpu_info: { r, b } with b "REVISION webgpu VENDOR", or r -1 when the
   * browser has no WebGPU adapter and -2 when the page has no server.
   */
  async info() {
    if (!this.url) return { r: -2 };
    if (typeof navigator === 'undefined' || !navigator.gpu) return { r: -1 };
    let rev;
    try {
      const res = await fetch(new URL('REVISION', this.url), { cache: 'no-cache' });
      if (!res.ok) return { r: -2 };
      rev = (await res.text()).trim();
    } catch {
      return { r: -2 };
    }
    const a = await navigator.gpu.requestAdapter().catch(() => null);
    if (!a) return { r: -1 };
    const vendor = (a.info?.vendor || 'unknown').replace(/\s+/g, '-');
    const b = new TextEncoder().encode(`${rev} webgpu ${vendor}`);
    return { r: b.length, b };
  }

  load() {
    this.loading ??= (async () => {
      const { default: make } = await import(this.url);
      this.mod = await make({
        h9gpuOut: (id, b) => this.conns.get(id)?.out.push(b),
        h9gpuKick: (id) => queueMicrotask(() => this.drain(id)),
        h9gpuLog: (m) => this.log(m),
      });
    })();
    return this.loading;
  }

  // Runs f on connection id once the module is loaded, in order.
  run(id, f) {
    const c = this.conns.get(id);
    if (!c) return;
    c.ops = c.ops.then(() => (c.dead ? undefined : f(c))).catch((e) => this.lose(id, c, `gpu server: ${e?.message ?? e}`));
  }

  lose(id, c, why) {
    if (!c.lost) c.lost = why;
    this.post(id, c);
  }

  post(id, c) {
    const frames = c.out.splice(0);
    const lost = c.lost ?? (c.ptr && this.mod ? this.str(this.mod._h9w_lost(c.ptr)) : null);
    const pending = c.ptr && this.mod ? this.mod._h9w_pending(c.ptr) : 0;
    this.notify({ type: 'gpu', id, frames, acked: c.acked, pending, lost }, frames.map((f) => f.buffer));
  }

  str(p) {
    return p ? this.mod.UTF8ToString(p) : null;
  }

  drain(id) {
    const c = this.conns.get(id);
    if (!c || !c.ptr || c.dead) return;
    this.mod._h9w_drain(c.ptr);
    this.post(id, c);
  }

  open(id) {
    const c = { ptr: 0, out: [], acked: 0, ops: this.load(), dead: false, lost: null };
    this.conns.set(id, c);
    this.run(id, (c) => {
      c.ptr = this.mod._h9w_new(id);
      if (!c.ptr) this.lose(id, c, "gpu server: can't create an instance");
    });
  }

  inject(id, idv, gen) {
    this.run(id, (c) => {
      c.acked++;
      if (!c.ptr) return this.post(id, c);
      if (this.mod._h9w_inject(c.ptr, idv, gen) !== 0) return this.lose(id, c, `bad instance handle ${idv} ${gen}`);
      this.drain(id);
    });
  }

  frame(id, b) {
    this.run(id, (c) => {
      c.acked++;
      if (!c.ptr) return this.post(id, c);
      const m = this.mod;
      const p = m._malloc(b.length);
      if (!p) return this.lose(id, c, 'gpu server: out of memory for a frame');
      m.HEAPU8.set(b, p);
      m._h9w_handle(c.ptr, p, b.length);
      m._free(p);
      m._h9w_drain(c.ptr);
      this.post(id, c);
    });
  }

  close(id) {
    const c = this.conns.get(id);
    if (!c) return;
    this.run(id, (c) => {
      c.dead = true;
      this.conns.delete(id);
      if (c.ptr) this.mod._h9w_free(c.ptr);
    });
  }
}

/**
 * The executor's gpu imports (src/gpu/web/backend.c), over `link`, a
 * HostLink, whose `gpus` hold each connection's copy of the host side's
 * notes.
 */
export function gpuImports(memory, link) {
  const u8 = (p, n) => new Uint8Array(memory().buffer, p >>> 0, n >>> 0);
  let next = 1;
  return {
    gpu_info: { op: async (p, n) => {
      const { r, b } = await link.op('gpu_info', []);
      if (r < 0) return r;
      const k = Math.min(r, n >>> 0);
      u8(p, k).set(b.subarray(0, k));
      return k;
    } },
    gpu_open: () => {
      const id = next++;
      link.gpus.set(id, { q: [], sent: 0, acked: 0, pending: 0, lost: null });
      link.req('gpu_open', [id]);
      return id;
    },
    gpu_inject: (id, idv, gen) => {
      const g = link.gpus.get(id);
      if (g) g.sent++; // acked by the host side's note after the injection
      link.req('gpu_inject', [id, idv >>> 0, gen >>> 0]);
    },
    gpu_send: (id, p, n) => {
      const g = link.gpus.get(id);
      if (!g) return;
      g.sent++;
      const b = u8(p, n).slice();
      link.req('gpu_frame', [id, b], [b.buffer]);
    },
    // The next return frame's length, copied to p; 0 for none; or minus
    // its length when it's over n.
    gpu_take: (id, p, n) => {
      const g = link.gpus.get(id);
      const f = g?.q[0];
      if (!f) return 0;
      if (f.length > n >>> 0) return -f.length;
      u8(p, f.length).set(f);
      g.q.shift();
      return f.length;
    },
    // 1 while busy, 2 once lost, with the reason copied to why.
    gpu_state: (id, why, n) => {
      const g = link.gpus.get(id);
      if (!g) return 2;
      let st = g.q.length || g.pending > 0 || g.acked < g.sent ? 1 : 0;
      if (g.lost) {
        st |= 2;
        if (n > 0) {
          const b = new TextEncoder().encode(g.lost).subarray(0, n);
          u8(why, b.length + 1).set([...b, 0]);
        }
      }
      return st;
    },
    gpu_close: (id) => {
      if (!link.gpus.delete(id)) return;
      link.req('gpu_close', [id]);
    },
  };
}

/** A gpu note from the host side, kept in `gpus`. */
export function gpuNote(gpus, m) {
  const g = gpus.get(m.id);
  if (!g) return;
  for (const f of m.frames) g.q.push(f instanceof Uint8Array ? f : new Uint8Array(f));
  g.acked = m.acked;
  g.pending = m.pending;
  if (m.lost) g.lost = m.lost;
}
