/*
 * StreamGrab — moteur de téléchargement HLS / DASH / progressif (page gestionnaire).
 * Segments -> fichiers OPFS (un par piste) -> ffmpeg.wasm (-c copy) -> fichier final.
 */
/* global SGHls */
import { FFmpeg } from '../lib/vendor/ffmpeg/index.js';

const PARALLEL = 6;
const RETRIES = 4;

const LANG3 = {
  fr: 'fre', en: 'eng', es: 'spa', de: 'ger', it: 'ita', pt: 'por', nl: 'dut', ja: 'jpn', ko: 'kor',
  zh: 'chi', ru: 'rus', ar: 'ara', pl: 'pol', tr: 'tur', sv: 'swe', no: 'nor', da: 'dan', fi: 'fin',
  hi: 'hin', he: 'heb', el: 'gre', cs: 'cze', hu: 'hun', ro: 'rum', uk: 'ukr', vi: 'vie', th: 'tha', id: 'ind'
};
function lang3(l) {
  if (!l) return null;
  const base = l.toLowerCase().split(/[-_]/)[0];
  if (base.length === 3) return base;
  return LANG3[base] || null;
}

export class Cancelled extends Error { constructor() { super('Annulé'); } }

/** Contrôle pause / annulation d'un job. */
export class JobControl {
  constructor() { this.abort = new AbortController(); this.paused = false; this._resume = null; }
  pause() { this.paused = true; }
  resume() { this.paused = false; if (this._resume) { this._resume(); this._resume = null; } }
  cancel() { this.abort.abort(); this.resume(); }
  async gate() {
    if (this.abort.signal.aborted) throw new Cancelled();
    if (this.paused) await new Promise((r) => { this._resume = r; });
    if (this.abort.signal.aborted) throw new Cancelled();
  }
}

// --- réseau --------------------------------------------------------------------------------------
async function setReferer(url, referer) {
  if (referer) await browser.runtime.sendMessage({ cmd: 'setReferer', url, referer });
}

async function fetchBytes(url, byterange, ctl) {
  let lastErr;
  for (let attempt = 0; attempt < RETRIES; attempt++) {
    await ctl.gate();
    try {
      const headers = {};
      if (byterange) headers.Range = `bytes=${byterange.offset}-${byterange.offset + byterange.length - 1}`;
      const res = await fetch(url, { headers, credentials: 'include', signal: ctl.abort.signal });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      return new Uint8Array(await res.arrayBuffer());
    } catch (e) {
      if (ctl.abort.signal.aborted) throw new Cancelled();
      lastErr = e;
      await new Promise((r) => setTimeout(r, 500 * (attempt + 1) ** 2));
    }
  }
  throw new Error(`Échec du segment ${url} : ${lastErr && lastErr.message}`);
}

async function fetchText(url, ctl) {
  const bytes = await fetchBytes(url, null, ctl);
  return new TextDecoder().decode(bytes);
}

const keyCache = new Map();
async function aesKey(uri, ctl) {
  if (!keyCache.has(uri)) {
    keyCache.set(uri, fetchBytes(uri, null, ctl).then((raw) =>
      crypto.subtle.importKey('raw', raw, { name: 'AES-CBC' }, false, ['decrypt'])));
  }
  return keyCache.get(uri);
}

// --- OPFS ----------------------------------------------------------------------------------------
async function opfsRoot() { return navigator.storage.getDirectory(); }

export async function opfsCleanup(prefix) {
  const root = await opfsRoot();
  for await (const name of root.keys()) {
    if (!prefix || name.startsWith(prefix)) await root.removeEntry(name).catch(() => {});
  }
}

/**
 * Télécharge une liste de segments (dans l'ordre) dans un fichier OPFS.
 * @param {{url:string, byterange?:object, key?:object, sequence?:number, map?:object}[]} segments
 * @param {{url:string, byterange?:object}|null} init
 * @returns {Promise<File>}
 */
async function downloadTrack(name, segments, init, ctl, onSegment) {
  const root = await opfsRoot();
  const handle = await root.getFileHandle(name, { create: true });
  const writer = await handle.createWritable();
  try {
    let lastMap = null;
    if (init) {
      await writer.write(await fetchBytes(init.url, init.byterange, ctl));
    }
    for (let i = 0; i < segments.length; i += PARALLEL) {
      await ctl.gate();
      const batch = segments.slice(i, i + PARALLEL);
      const datas = await Promise.all(batch.map(async (seg) => {
        let data = await fetchBytes(seg.url, seg.byterange, ctl);
        if (seg.key && seg.key.method === 'AES-128' && seg.key.uri) {
          const key = await aesKey(seg.key.uri, ctl);
          data = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-CBC', iv: SGHls.ivFor(seg) }, key, data));
        }
        return data;
      }));
      for (let k = 0; k < batch.length; k++) {
        const seg = batch[k];
        if (seg.map && (!lastMap || lastMap.url !== seg.map.url)) {
          await writer.write(await fetchBytes(seg.map.url, seg.map.byterange, ctl));
          lastMap = seg.map;
        }
        await writer.write(datas[k]);
        onSegment(datas[k].length);
      }
    }
    await writer.close();
  } catch (e) {
    await writer.abort().catch(() => {});
    throw e;
  }
  const file = await handle.getFile();
  return file;
}

function extFor(segments, fallback) {
  if (segments.some((s) => s.map)) return 'mp4';
  const m = /\.(ts|aac|mp4|m4s|m4a|m4v|webm|mp3|ac3|ec3)(\?|$)/i.exec((segments[0] && segments[0].url) || '');
  if (!m) return fallback;
  const e = m[1].toLowerCase();
  return e === 'm4s' || e === 'm4a' || e === 'm4v' ? 'mp4' : e;
}

// --- ffmpeg --------------------------------------------------------------------------------------
let ffmpegPromise = null;
export function getFFmpeg(onLog) {
  if (!ffmpegPromise) {
    ffmpegPromise = (async () => {
      const ff = new FFmpeg();
      if (onLog) ff.on('log', ({ message }) => onLog(message));
      const base = browser.runtime.getURL('lib/vendor/ffmpeg/');
      await ff.load({ coreURL: base + 'ffmpeg-core.js', wasmURL: base + 'ffmpeg-core.wasm' });
      return ff;
    })();
    ffmpegPromise.catch(() => { ffmpegPromise = null; });
  }
  return ffmpegPromise;
}

/**
 * inputs : [{ file: File, kind: 'video'|'audio'|'muxed', language?, title? }]
 * Retourne un Blob du fichier final.
 */
async function mux(jobId, inputs, container, onProgress) {
  const ff = await getFFmpeg();
  const dir = `/in-${jobId}`;
  const out = `out-${jobId}.${container}`;
  let mounted = false;
  const names = inputs.map((x) => x.file.name);
  await ff.createDir(dir);
  try {
    await ff.mount('WORKERFS', { files: inputs.map((x) => x.file) }, dir);
    mounted = true;
  } catch (e) {
    // WORKERFS indisponible : copie en mémoire (limite ~2 Go).
    for (const x of inputs) await ff.writeFile(`${dir}/${x.file.name}`, new Uint8Array(await x.file.arrayBuffer()));
  }
  const progressCb = ({ progress }) => onProgress(Math.max(0, Math.min(1, progress || 0)));
  ff.on('progress', progressCb);
  try {
    const args = [];
    names.forEach((n) => args.push('-i', `${dir}/${n}`));
    let audioIdx = 0;
    const meta = [];
    inputs.forEach((x, i) => {
      if (x.kind === 'video') args.push('-map', `${i}:v:0`);
      else if (x.kind === 'muxed') { args.push('-map', `${i}:v:0?`); if (x.withAudio) { args.push('-map', `${i}:a?`); audioIdx++; } }
      else if (x.kind === 'audio') {
        args.push('-map', `${i}:a:0`);
        const l3 = lang3(x.language);
        if (l3) meta.push(`-metadata:s:a:${audioIdx}`, `language=${l3}`);
        if (x.title) meta.push(`-metadata:s:a:${audioIdx}`, `title=${x.title}`);
        meta.push(`-disposition:a:${audioIdx}`, audioIdx === 0 ? 'default' : '0');
        audioIdx++;
      }
    });
    args.push(...meta, '-c', 'copy', out);
    const code = await ff.exec(args);
    if (code !== 0) throw new Error(`ffmpeg a échoué (code ${code})`);
    const data = await ff.readFile(out);
    return new Blob([data.buffer], { type: container === 'mp4' ? 'video/mp4' : 'video/x-matroska' });
  } finally {
    ff.off('progress', progressCb);
    await ff.deleteFile(out).catch(() => {});
    if (mounted) await ff.unmount(dir).catch(() => {});
    else for (const n of names) await ff.deleteFile(`${dir}/${n}`).catch(() => {});
    await ff.deleteDir(dir).catch(() => {});
  }
}

// --- enregistrement ------------------------------------------------------------------------------
export function safeName(s) {
  return (s || 'video').replace(/[\\/:*?"<>|\u0000-\u001f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 120) || 'video';
}

async function saveBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const id = await browser.downloads.download({ url, filename, saveAs: false, conflictAction: 'uniquify' });
  const onChanged = (d) => {
    if (d.id === id && d.state && d.state.current !== 'in_progress') {
      URL.revokeObjectURL(url);
      browser.downloads.onChanged.removeListener(onChanged);
    }
  };
  browser.downloads.onChanged.addListener(onChanged);
  return id;
}

// --- jobs ----------------------------------------------------------------------------------------
/**
 * Exécute un job. report({ phase, progress, status }) est appelé régulièrement.
 * Retourne { filename, size }.
 */
export async function runJob(job, ctl, report) {
  await setReferer(job.url, job.pageUrl);
  const base = safeName(job.title) + (job.quality && job.quality.height ? ` [${job.quality.height}p]` : '');

  if (job.kind === 'progressive') {
    const ext = job.quality.ext || 'mp4';
    const opts = { url: job.url, filename: `${base}.${ext}`, conflictAction: 'uniquify', saveAs: false };
    let id;
    try { id = await browser.downloads.download({ ...opts, headers: [{ name: 'Referer', value: job.pageUrl }] }); }
    catch (e) { id = await browser.downloads.download(opts); }
    report({ phase: 'handoff', progress: 1, status: 'Confié au gestionnaire de téléchargements de Firefox' });
    return { filename: opts.filename, downloadId: id };
  }

  const tracks = []; // { name, segments, init, kind, language, title }
  if (job.kind === 'hls') {
    report({ phase: 'prepare', progress: 0, status: 'Lecture des playlists…' });
    const vText = await fetchText(job.quality.url, ctl);
    const vPl = SGHls.parse(vText, job.quality.url);
    if (vPl.type !== 'media') throw new Error('Playlist de variante inattendue');
    if (vPl.drm) throw new Error('Contenu protégé par DRM');
    const separate = [];
    let muxedAudio = !(job.audios && job.audios.length); // pas de choix audio => audio intégré à la variante
    for (const a of job.audios || []) {
      const candidates = (job.renditions || []).filter((r) => r.language === a.language && r.name === a.name);
      const rend = candidates.find((r) => r.groupId === job.quality.audioGroup) || candidates[0];
      if (!rend || !rend.url) { muxedAudio = true; continue; }
      separate.push({ rend, label: a });
    }
    tracks.push({ name: `${job.id}-v`, segments: vPl.segments, init: null, kind: 'muxed', withAudio: muxedAudio });
    for (let i = 0; i < separate.length; i++) {
      const { rend } = separate[i];
      const aText = await fetchText(rend.url, ctl);
      const aPl = SGHls.parse(aText, rend.url);
      if (aPl.drm) throw new Error('Piste audio protégée par DRM');
      tracks.push({ name: `${job.id}-a${i}`, segments: aPl.segments, init: null, kind: 'audio', language: rend.language, title: rend.name });
    }
  } else if (job.kind === 'dash') {
    const v = job.quality.track;
    tracks.push({ name: `${job.id}-v`, segments: v.segments, init: v.init, kind: 'video', webm: /webm/.test(v.mimeType || '') });
    (job.audios || []).forEach((a, i) => {
      const t = a.track;
      tracks.push({ name: `${job.id}-a${i}`, segments: t.segments, init: t.init, kind: 'audio', language: t.language, title: t.label || a.label, webm: /webm/.test(t.mimeType || '') });
    });
  } else {
    throw new Error('Type de flux inconnu : ' + job.kind);
  }

  const totalSegs = tracks.reduce((n, t) => n + t.segments.length, 0) || 1;
  let doneSegs = 0, bytes = 0;
  const started = Date.now();
  const inputs = [];
  for (const t of tracks) {
    const ext = job.kind === 'dash' ? (t.webm ? 'webm' : 'mp4') : extFor(t.segments, 'ts');
    const file = await downloadTrack(`${t.name}.${ext}`, t.segments, t.init, ctl, (n) => {
      doneSegs++; bytes += n;
      const secs = (Date.now() - started) / 1000;
      const rate = secs > 0 ? bytes / secs : 0;
      report({
        phase: 'download', progress: 0.9 * doneSegs / totalSegs, bytes,
        status: `${t.kind === 'audio' ? 'Audio' : 'Vidéo'} · ${doneSegs}/${totalSegs} segments · ${(bytes / 1e6).toFixed(1)} Mo · ${(rate / 1e6).toFixed(1)} Mo/s`
      });
    });
    inputs.push({ ...t, file });
  }

  await ctl.gate();
  report({ phase: 'mux', progress: 0.9, status: 'Chargement de ffmpeg…' });
  const container = tracks.some((t) => t.webm) ? 'mkv' : 'mp4';
  let blob, filename = `${base}.${container}`;
  try {
    blob = await mux(job.id, inputs, container, (p) => report({ phase: 'mux', progress: 0.9 + 0.1 * p, status: 'Assemblage (ffmpeg)…' }));
  } catch (e) {
    if (inputs.length === 1) {
      // Repli : fichier brut (souvent .ts lisible par VLC).
      const f = inputs[0].file;
      const ext = f.name.split('.').pop();
      blob = f;
      filename = `${base}.${ext}`;
      report({ phase: 'mux', progress: 1, status: 'Assemblage impossible, enregistrement du flux brut (.' + ext + ')' });
    } else {
      throw e;
    }
  }
  await saveBlob(blob, filename);
  // Laisse le temps au téléchargement de lire le blob avant de nettoyer l'OPFS.
  setTimeout(() => opfsCleanup(job.id).catch(() => {}), 60000);
  return { filename, size: blob.size };
}
