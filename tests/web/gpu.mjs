// The GPU device on the web host (design/gpu-web.md) in Chromium with
// WebGPU: serves zig-out/web and a test page beside it, and runs
// gpu-client's Linux WebGPU programs (src/gpu/client/test) in an arm64
// Alpine root on ha64, with --gpu, so their Dawn Wire reaches the GPU
// server in the machine's host Worker and replays onto navigator.gpu.
// Each case is named as the proposal names it, with its tag, [gpu-web].
//
//     node tests/web/gpu.mjs [zig-out/web] [gpu-client/arm64-musl] [alpine-arm64]
//
// Needs Playwright with Chromium, `zig build web gpu-web`, `zig build
// gpu-client`, and `scripts/fetch.sh alpine-arm64`. Chromium's WebGPU is
// SwiftShader's here (--use-webgpu-adapter=swiftshader) unless H9_TEST_GPU
// names flags of its own, such as --use-angle=vulkan.
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';

const require = createRequire(import.meta.url);
const { chromium } = require('playwright');

const dir = path.resolve(process.argv[2] ?? 'zig-out/web');
const client = path.resolve(process.argv[3] ?? 'zig-out/gpu-client/arm64-musl');
const alpine = path.resolve(process.argv[4] ?? '.local/linux/alpine-arm64');

for (const [what, p] of [['zig build web', path.join(dir, 'h9.wasm')], ['zig build gpu-web', path.join(dir, 'gpu/h9gpu-server.mjs')],
  ['zig build gpu-client', path.join(client, 'clear')], ['scripts/fetch.sh alpine-arm64', path.join(alpine, 'lib/ld-musl-aarch64.so.1')]]) {
  if (!existsSync(p)) {
    console.log(`skip: no ${p} (${what})`);
    process.exit(0);
  }
}

// The guest's root: musl from Alpine, and gpu-client's library and
// programs in /root/gpu, packed as tools/webroot.zig packs an archive.
async function rootArchive() {
  const files = [
    ['lib/ld-musl-aarch64.so.1', path.join(alpine, 'lib/ld-musl-aarch64.so.1'), 0o100755],
    ['lib/libc.musl-aarch64.so.1', path.join(alpine, 'lib/ld-musl-aarch64.so.1'), 0o100755],
    ['bin/busybox', path.join(alpine, 'bin/busybox'), 0o100755],
    ['etc/passwd', path.join(alpine, 'etc/passwd'), 0o100644],
    ['etc/group', path.join(alpine, 'etc/group'), 0o100644],
    ...['libwebgpu_h9.so', 'clear', 'compute', 'bigwrite'].map((f) => [`root/gpu/${f}`, path.join(client, f), 0o100755]),
  ];
  const parts = [Buffer.from('h9root1\n')];
  const entry = (name, mode, data) => {
    const n = Buffer.from(name);
    const h = Buffer.alloc(4 + n.length + 8);
    h.writeUInt32LE(n.length, 0);
    n.copy(h, 4);
    h.writeUInt32LE(mode, 4 + n.length);
    h.writeUInt32LE(data.length, 8 + n.length);
    parts.push(h, data);
  };
  for (const d of ['dev', 'proc', 'sys', 'tmp', '9', 'mnt/term/cwd', 'root']) entry(d, 0o40775, Buffer.alloc(0));
  for (const [name, p, mode] of files) entry(name, mode, await readFile(p));
  return Buffer.concat(parts);
}

const testPage = `<!doctype html>
<meta charset="utf-8">
<link rel="icon" href="data:,">
<script type="module">
import { createMachine } from './h9-web.js';
const dec = new TextDecoder();
window.run = async (argv) => {
  const t = { out: '', code: undefined, error: undefined };
  const m = await createMachine({ mounts: [{ archive: 'gpu-root.h9a', dst: '#L' }], arch: 'arm64', gpu: true,
    terminal: { write: (b) => { t.out += dec.decode(b, { stream: true }); } } });
  try { t.code = await m.run(argv); } catch (e) { t.error = e.message; }
  return t;
};
window.ready = true;
</script>`;

const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.wasm': 'application/wasm' };
const archive = await rootArchive();
const server = createServer(async (req, res) => {
  const name = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (name === '/gpu-test.html') return res.writeHead(200, { 'content-type': 'text/html' }).end(testPage);
  if (name === '/gpu-root.h9a') return res.writeHead(200, { 'content-type': 'application/octet-stream' }).end(archive);
  const p = path.join(dir, name);
  try {
    const body = await readFile(p);
    res.writeHead(200, { 'content-type': types[path.extname(p)] ?? 'application/octet-stream' });
    res.end(body);
  } catch {
    res.writeHead(404).end();
  }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const url = `http://127.0.0.1:${server.address().port}/`;

const flags = process.env.H9_TEST_GPU ? process.env.H9_TEST_GPU.split(/\s+/) : ['--use-webgpu-adapter=swiftshader'];
const browser = await chromium.launch({ args: ['--enable-unsafe-webgpu', '--enable-features=Vulkan', ...flags] });
const page = await browser.newPage();
const errors = [];
page.on('pageerror', (e) => errors.push(e.message));
page.on('console', (m) => { if (process.env.H9_TEST_VERBOSE || m.type() === 'error') errors.push(m.text()); });
await page.goto(url + 'gpu-test.html');
await page.waitForFunction(() => window.ready);
if (!(await page.evaluate(() => (navigator.gpu ? navigator.gpu.requestAdapter().then((a) => !!a) : false)))) {
  console.log('skip: this Chromium has no WebGPU adapter');
  await browser.close();
  server.close();
  process.exit(0);
}

let failed = 0;
async function test(name, f) {
  const t0 = Date.now();
  errors.length = 0;
  try {
    await f();
    console.log(`ok: ${name} (${((Date.now() - t0) / 1000).toFixed(1)} s)`);
  } catch (e) {
    failed++;
    console.log(`FAIL: ${name}: ${e.message}${errors.length ? `\n  console: ${errors.join('\n  ')}` : ''}`);
  }
}

// Runs a gpu-client program, which prints "NAME: ok" and exits 0.
async function program(name) {
  const t = await page.evaluate((argv) => window.run(argv), [`/root/gpu/${name}`]);
  if (t.error) throw new Error(`the run failed: ${t.error}; output: ${JSON.stringify(t.out)}`);
  if (t.code !== 0 || !t.out.includes(`${name}: ok`)) throw new Error(`exit ${t.code}; output: ${JSON.stringify(t.out)}`);
}

await test('a Linux WebGPU program clears a texture, copies it to a buffer, maps it, and reads the color back [gpu-web]', () => program('clear'));
await test('a Linux WebGPU program runs a compute shader and reads the result [gpu-web]', () => program('compute'));
await test("a Linux WebGPU program's 8 MiB writeTexture crosses wire as one frame and reads back whole [gpu-web]", () => program('bigwrite'));

await browser.close();
server.close();
if (failed) {
  console.log(`${failed} failed`);
  process.exit(1);
}
