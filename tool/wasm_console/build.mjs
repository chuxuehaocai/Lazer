import { build } from 'esbuild';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';

const root = new URL('./', import.meta.url);
const read = path => readFile(new URL(path, root), 'utf8');
const dist = new URL('../../assets/wasm_console/', root);
const kernel = await readFile(new URL('./node_modules/unkernel/dist/unkernel.wasm', root));
const js = await build({
  entryPoints: [fileURLToPath(new URL('terminal.js', root))],
  bundle: true, write: false, format: 'esm', minify: true, legalComments: 'none',
  define: { KERNEL_BYTES: String(kernel.length), KERNEL_SHA256: JSON.stringify(createHash('sha256').update(kernel).digest('hex')) },
});
const xtermCss = await read('node_modules/@xterm/xterm/css/xterm.css');
const html = (await read('terminal.html'))
  .replace('/* XTERM_CSS */', () => xtermCss)
  .replace('/* CONSOLE_JS */', () => js.outputFiles[0].text.replace(/<\/script/gi, '<\\/script'));
await mkdir(dist, { recursive: true });
await writeFile(new URL('index.html', dist), html);
await writeFile(new URL('licenses.txt', dist), (await Promise.all([
  'unkernel/LICENSE-MIT', 'unkernel/THIRD-PARTY.md', '@xterm/xterm/LICENSE', '@xterm/addon-fit/LICENSE',
].map(name => read('node_modules/' + name)))).join('\n\n'));

