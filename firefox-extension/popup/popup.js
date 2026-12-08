'use strict';

const $ = (sel, el = document) => el.querySelector(sel);

function fmtSize(b) {
  if (!b) return '';
  if (b >= 1e9) return (b / 1e9).toFixed(2) + ' Go';
  if (b >= 1e6) return Math.round(b / 1e6) + ' Mo';
  return Math.round(b / 1e3) + ' ko';
}
function fmtDuration(s) {
  if (!s) return '';
  s = Math.round(s);
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
  return (h ? h + ':' + String(m).padStart(2, '0') : m) + ':' + String(sec).padStart(2, '0');
}
function hostOf(u) { try { return new URL(u).host; } catch { return ''; } }

let currentTab;

async function load(force) {
  const list = $('#list');
  list.innerHTML = '<p class="empty">Analyse des flux…</p>';
  [currentTab] = await browser.tabs.query({ active: true, currentWindow: true });
  const streams = await browser.runtime.sendMessage({ cmd: 'getStreams', tabId: currentTab.id, force });
  list.innerHTML = '';
  if (!streams || !streams.length) {
    list.innerHTML = '<p class="empty">Aucun flux vidéo détecté sur cette page.<br>Lancez la lecture de la vidéo puis rouvrez ce panneau.</p>';
    return;
  }
  streams.forEach((s) => list.appendChild(renderCard(s)));
}

function renderCard(s) {
  const node = $('#card').content.firstElementChild.cloneNode(true);
  const info = s.info || {};
  const badge = $('.badge', node);
  const title = s.title || currentTab.title || 'Vidéo';
  badge.textContent = info.drm ? 'DRM' : s.kind;
  badge.classList.add(info.drm ? 'drm' : s.kind);
  $('.title', node).textContent = title;
  $('.title', node).title = s.url;
  $('.sub', node).textContent = [hostOf(s.url), fmtDuration(info.duration)].filter(Boolean).join(' · ');

  const warn = $('.warn', node);
  const dlBtn = $('.dl', node);
  const block = (msg) => { warn.hidden = false; warn.textContent = msg; dlBtn.disabled = true; node.classList.add('disabled'); };

  const sel = $('.quality', node);
  (info.qualities || []).forEach((q, i) => {
    const o = document.createElement('option');
    o.value = String(i);
    o.textContent = q.label + (q.estSize ? ' · ~' + fmtSize(q.estSize) : '');
    sel.appendChild(o);
  });

  const fs = $('.audios', node);
  if ((info.audios || []).length) {
    fs.hidden = false;
    info.audios.forEach((a, i) => {
      const l = document.createElement('label');
      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.value = String(i);
      cb.checked = a.default || i === 0;
      l.append(cb, document.createTextNode(a.label));
      fs.appendChild(l);
    });
  }

  if (info.error) block('Analyse impossible : ' + info.error);
  else if (info.drm) block('Contenu protégé par DRM : téléchargement impossible.');
  else if (info.live) block('Flux en direct : non pris en charge.');
  else if (!(info.qualities || []).length) block('Aucune piste téléchargeable.');

  dlBtn.addEventListener('click', async () => {
    const quality = info.qualities[Number(sel.value)];
    const audios = Array.from(fs.querySelectorAll('input:checked')).map((cb) => info.audios[Number(cb.value)]);
    if (info.audios && info.audios.length && !audios.length) {
      warn.hidden = false; warn.textContent = 'Choisissez au moins une piste audio.'; return;
    }
    const job = {
      id: crypto.randomUUID(),
      kind: s.kind,
      url: s.url,
      pageUrl: s.pageUrl || currentTab.url,
      title,
      poster: s.poster,
      duration: info.duration,
      quality,
      audios,
      renditions: info.renditions || [],
      createdAt: Date.now()
    };
    dlBtn.disabled = true;
    await browser.runtime.sendMessage({ cmd: 'download', job });
    const done = document.createElement('span');
    done.className = 'done';
    done.textContent = '✓ Ajouté au gestionnaire';
    dlBtn.after(done);
  });

  $('.copy', node).addEventListener('click', () => navigator.clipboard.writeText(s.url));
  return node;
}

$('#refresh').addEventListener('click', () => load(true));
$('#manager').addEventListener('click', () => { browser.runtime.sendMessage({ cmd: 'openManager' }); window.close(); });
load(false);
