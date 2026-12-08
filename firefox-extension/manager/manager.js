/*
 * StreamGrab — page gestionnaire : file d'attente, progression, pause/reprise, historique.
 */
import { runJob, JobControl, Cancelled, getFFmpeg, opfsCleanup } from './engine.js';

const $ = (s, el = document) => el.querySelector(s);
const MAX_PARALLEL = 2;
const HISTORY_KEY = 'history';

/** @type {Map<string, {job:any, ctl:JobControl, state:string, progress:number, status:string, el:HTMLElement}>} */
const active = new Map();
const queue = [];
let running = 0;

function fmtSize(b) {
  if (!b) return '';
  return b >= 1e9 ? (b / 1e9).toFixed(2) + ' Go' : Math.round(b / 1e6) + ' Mo';
}

function subtitle(job) {
  const parts = [job.quality && job.quality.label];
  if (job.audios && job.audios.length) parts.push(job.audios.map((a) => a.language || a.label).join(', '));
  return parts.filter(Boolean).join(' · ');
}

function makeTile(job) {
  const el = $('#tile').content.firstElementChild.cloneNode(true);
  $('.thumb img', el).src = job.poster || '';
  $('.thumb img', el).onerror = function () { this.removeAttribute('src'); };
  const badge = $('.badge', el);
  badge.textContent = job.kind;
  badge.classList.add(job.kind);
  $('.title', el).textContent = job.title;
  $('.title', el).title = job.url;
  $('.sub', el).textContent = subtitle(job);
  return el;
}

function button(label, onClick, cls = '') {
  const b = document.createElement('button');
  b.textContent = label;
  b.className = cls;
  b.addEventListener('click', onClick);
  return b;
}

function renderEntry(entry) {
  const el = entry.el;
  el.classList.toggle('done', entry.state === 'done');
  el.classList.toggle('error', entry.state === 'error');
  $('.fill', el).style.width = Math.round(entry.progress * 100) + '%';
  $('.status', el).textContent = entry.status;
  const actions = $('.actions', el);
  actions.innerHTML = '';
  if (entry.state === 'running') {
    actions.append(button('Pause', () => { entry.ctl.pause(); entry.state = 'paused'; entry.status = 'En pause'; renderEntry(entry); }));
    actions.append(button('Annuler', () => entry.ctl.cancel(), 'ghost'));
  } else if (entry.state === 'paused') {
    actions.append(button('Reprendre', () => { entry.state = 'running'; entry.ctl.resume(); renderEntry(entry); }, 'primary'));
    actions.append(button('Annuler', () => entry.ctl.cancel(), 'ghost'));
  } else if (entry.state === 'queued') {
    actions.append(button('Retirer', () => { queue.splice(queue.indexOf(entry), 1); removeActive(entry); }, 'ghost'));
  } else if (entry.state === 'error') {
    actions.append(button('Réessayer', () => { removeActive(entry); addJob(entry.job); }, 'primary'));
    actions.append(button('Retirer', () => removeActive(entry), 'ghost'));
  }
}

function removeActive(entry) {
  active.delete(entry.job.id);
  entry.el.remove();
  if (!active.size) $('#active').innerHTML = '<p class="empty">Aucun téléchargement en cours.</p>';
}

function addJob(job) {
  const container = $('#active');
  const empty = $('.empty', container);
  if (empty) empty.remove();
  const entry = { job, ctl: new JobControl(), state: 'queued', progress: 0, status: 'En attente…', el: makeTile(job) };
  active.set(job.id, entry);
  container.prepend(entry.el);
  renderEntry(entry);
  queue.push(entry);
  pump();
}

async function pump() {
  while (running < MAX_PARALLEL && queue.length) {
    const entry = queue.shift();
    running++;
    run(entry).finally(() => { running--; pump(); });
  }
}

async function run(entry) {
  entry.state = 'running';
  renderEntry(entry);
  let lastRender = 0;
  try {
    const result = await runJob(entry.job, entry.ctl, (r) => {
      entry.progress = r.progress;
      if (entry.state !== 'paused') entry.status = r.status;
      const now = Date.now();
      if (now - lastRender > 250 || r.progress >= 1) { lastRender = now; renderEntry(entry); }
    });
    entry.state = 'done';
    entry.progress = 1;
    await addHistory({ ...summary(entry.job), filename: result.filename, size: result.size, finishedAt: Date.now() });
    removeActive(entry);
  } catch (e) {
    if (e instanceof Cancelled) {
      opfsCleanup(entry.job.id).catch(() => {});
      removeActive(entry);
      return;
    }
    console.error(e);
    entry.state = 'error';
    entry.status = 'Erreur : ' + (e && e.message || e);
    renderEntry(entry);
    opfsCleanup(entry.job.id).catch(() => {});
  }
}

function summary(job) {
  return { id: job.id, kind: job.kind, title: job.title, url: job.url, pageUrl: job.pageUrl, poster: job.poster, quality: { label: job.quality && job.quality.label }, audios: (job.audios || []).map((a) => ({ label: a.label, language: a.language })) };
}

// --- historique ----------------------------------------------------------------------------------
async function getHistory() {
  const d = await browser.storage.local.get(HISTORY_KEY);
  return d[HISTORY_KEY] || [];
}
async function addHistory(item) {
  const h = await getHistory();
  h.unshift(item);
  await browser.storage.local.set({ [HISTORY_KEY]: h.slice(0, 200) });
  renderHistory();
}
async function renderHistory() {
  const h = await getHistory();
  const c = $('#history');
  c.innerHTML = '';
  if (!h.length) { c.innerHTML = '<p class="empty">Rien pour l\'instant.</p>'; return; }
  for (const item of h) {
    const el = makeTile(item);
    el.classList.add('done');
    $('.fill', el).style.width = '100%';
    $('.status', el).textContent = [item.filename, fmtSize(item.size), new Date(item.finishedAt).toLocaleString()].filter(Boolean).join(' · ');
    const actions = $('.actions', el);
    actions.append(button('Afficher', async () => {
      const found = await browser.downloads.search({ filenameRegex: item.filename.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '$', limit: 1 });
      if (found[0]) browser.downloads.show(found[0].id);
    }));
    actions.append(button('Page source', () => browser.tabs.create({ url: item.pageUrl }), 'ghost'));
    actions.append(button('Supprimer', async () => {
      const list = (await getHistory()).filter((x) => x.id !== item.id);
      await browser.storage.local.set({ [HISTORY_KEY]: list });
      renderHistory();
    }, 'ghost'));
    c.append(el);
  }
}

$('#clear').addEventListener('click', async () => { await browser.storage.local.set({ [HISTORY_KEY]: [] }); renderHistory(); });

// --- réception des jobs ------------------------------------------------------------------------
async function takeJobs() {
  const jobs = await browser.runtime.sendMessage({ cmd: 'takeJobs' });
  (jobs || []).forEach(addJob);
}
browser.runtime.onMessage.addListener((msg) => { if (msg && msg.cmd === 'jobsAvailable') takeJobs(); });

window.addEventListener('beforeunload', (e) => {
  if ([...active.values()].some((x) => x.state === 'running' || x.state === 'paused' || x.state === 'queued')) {
    e.preventDefault();
    e.returnValue = '';
  }
});

// Préchargement de ffmpeg en tâche de fond.
getFFmpeg().then(() => { $('#engine').textContent = 'ffmpeg : prêt'; })
  .catch((e) => { $('#engine').textContent = 'ffmpeg indisponible (' + e.message + ')'; });

opfsCleanup('').catch(() => {}); // restes d'une session précédente
renderHistory();
takeJobs();
