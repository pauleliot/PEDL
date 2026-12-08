#!/usr/bin/env node
// Copie le code partagé (shared/detector) vers l'extension Firefox et l'app iOS,
// et les fichiers ffmpeg.wasm (node_modules) vers firefox-extension/lib/vendor.
// Usage : node tools/sync-shared.mjs [--no-vendor]
import { readFile, writeFile, mkdir, copyFile, access, readdir } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const p = (...s) => join(root, ...s);

async function exists(f) { try { await access(f); return true; } catch { return false; } }

async function write(target, content) {
  await mkdir(dirname(target), { recursive: true });
  await writeFile(target, content);
  console.log('  ->', target.replace(root, '.'));
}

const header = '/* FICHIER GÉNÉRÉ par tools/sync-shared.mjs — modifier shared/detector/ à la place. */\n';
const classify = await readFile(p('shared/detector/classify.js'), 'utf8');
const sniffer = await readFile(p('shared/detector/sniffer.js'), 'utf8');
const detector = header + classify + '\n' + sniffer;

console.log('Détecteur partagé :');
await write(p('firefox-extension/content/detector.js'), detector);
await write(p('firefox-extension/lib/classify.js'), header + classify);
await write(p('ios/StreamGrab/SGResources/detector.js'), detector);

if (!process.argv.includes('--no-vendor')) {
  console.log('Vendor ffmpeg.wasm :');
  const ffmpegDist = p('node_modules/@ffmpeg/ffmpeg/dist/esm');
  const coreDist = p('node_modules/@ffmpeg/core/dist/esm');
  if (!(await exists(ffmpegDist)) || !(await exists(coreDist))) {
    console.warn('  ! @ffmpeg/ffmpeg ou @ffmpeg/core absent : lancer `npm install` d\'abord.');
  } else {
    const out = p('firefox-extension/lib/vendor/ffmpeg');
    await mkdir(out, { recursive: true });
    for (const f of await readdir(ffmpegDist)) {
      if (!/\.(m?js)$/.test(f)) continue;
      await copyFile(join(ffmpegDist, f), join(out, f));
      console.log('  ->', join('firefox-extension/lib/vendor/ffmpeg', f));
    }
    for (const f of ['ffmpeg-core.js', 'ffmpeg-core.wasm']) {
      await copyFile(join(coreDist, f), join(out, f));
      console.log('  ->', join('firefox-extension/lib/vendor/ffmpeg', f));
    }
  }
}
console.log('OK');
