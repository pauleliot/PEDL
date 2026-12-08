/*
 * StreamGrab — background (event page Firefox MV3).
 * - Mémorise par onglet les flux repérés (content script + webRequest).
 * - Analyse les manifestes à la demande du popup (cache).
 * - Transmet les demandes de téléchargement au gestionnaire (manager/manager.html).
 */
/* global SGClassify, SGAnalyze */
'use strict';

const EXT_ORIGIN = browser.runtime.getURL('');
const MANAGER_URL = browser.runtime.getURL('manager/manager.html');
const tabs = new Map();          // tabId -> Map(normalizedUrl -> stream)
const analyses = new Map();      // normalizedUrl -> Promise<info>
const pendingJobs = [];

function tabStreams(tabId) {
  if (!tabs.has(tabId)) tabs.set(tabId, new Map());
  return tabs.get(tabId);
}

async function persist(tabId) {
  const list = Array.from(tabStreams(tabId).values());
  try { await browser.storage.session.set({ ['tab:' + tabId]: list }); } catch (e) { /* ignore */ }
}

async function restore(tabId) {
  if (tabs.has(tabId)) return;
  try {
    const data = await browser.storage.session.get('tab:' + tabId);
    const list = data['tab:' + tabId] || [];
    const m = tabStreams(tabId);
    list.forEach((s) => m.set(SGClassify.normalize(s.url), s));
  } catch (e) { /* ignore */ }
}

function updateBadge(tabId) {
  const n = tabStreams(tabId).size;
  browser.action.setBadgeText({ tabId, text: n ? String(n) : '' }).catch(() => {});
  browser.action.setBadgeBackgroundColor({ tabId, color: '#E50914' }).catch(() => {});
}

async function addStream(tabId, s) {
  if (tabId < 0 || !s || !s.url) return;
  await restore(tabId);
  const kind = s.kind || SGClassify.classify(s.url, s.contentType);
  if (!kind) return;
  const key = SGClassify.normalize(s.url);
  const map = tabStreams(tabId);
  const existing = map.get(key);
  if (existing) {
    // Complète les infos (titre/poster) si le content script en sait plus que webRequest.
    if (!existing.title && s.title) existing.title = s.title;
    if (!existing.poster && s.poster) existing.poster = s.poster;
    return;
  }
  map.set(key, {
    url: s.url, kind, contentType: s.contentType || null, pageUrl: s.pageUrl || null,
    title: s.title || '', poster: s.poster || null, ts: s.ts || Date.now()
  });
  updateBadge(tabId);
  persist(tabId);
}

// --- Détection côté réseau (capte aussi les workers et les requêtes d'avant l'injection) ----
browser.webRequest.onHeadersReceived.addListener((d) => {
  if (d.tabId < 0) return;
  if ((d.originUrl || '').startsWith(EXT_ORIGIN)) return;
  const h = (d.responseHeaders || []).find((x) => x.name.toLowerCase() === 'content-type');
  const ct = h ? h.value : null;
  const kind = SGClassify.classify(d.url, ct);
  if (!kind) return;
  if (kind === 'progressive') {
    const len = (d.responseHeaders || []).find((x) => x.name.toLowerCase() === 'content-length');
    if (len && parseInt(len.value, 10) < 200 * 1024 && d.statusCode !== 206) return; // pubs/aperçus minuscules
  }
  browser.tabs.get(d.tabId).then((tab) => {
    addStream(d.tabId, { url: d.url, kind, contentType: ct, pageUrl: tab.url, title: tab.title });
  }).catch(() => {});
}, { urls: ['<all_urls>'], types: ['xmlhttprequest', 'media', 'object', 'other'] }, ['responseHeaders']);

// Nouvelle page dans l'onglet => on repart de zéro.
browser.webNavigation.onCommitted.addListener((d) => {
  if (d.frameId !== 0) return;
  tabs.set(d.tabId, new Map());
  updateBadge(d.tabId);
  persist(d.tabId);
});

browser.tabs.onRemoved.addListener((tabId) => {
  tabs.delete(tabId);
  browser.storage.session.remove('tab:' + tabId).catch(() => {});
});

// --- Analyse ------------------------------------------------------------------------------------
function analyzeCached(stream, force) {
  const key = SGClassify.normalize(stream.url);
  if (force || !analyses.has(key)) analyses.set(key, SGAnalyze.analyze(stream));
  return analyses.get(key);
}

async function getStreams(tabId, force) {
  await restore(tabId);
  const list = Array.from(tabStreams(tabId).values());
  const results = await Promise.all(list.map(async (s) => ({ ...s, info: await analyzeCached(s, force) })));
  // Masque les playlists media HLS déjà couvertes par un master détecté.
  const covered = new Set();
  results.forEach((r) => (r.info.variantUrls || []).forEach((u) => covered.add(SGClassify.normalize(u))));
  (results.flatMap((r) => (r.info.renditions || []).map((a) => a.url)).filter(Boolean)).forEach((u) => covered.add(SGClassify.normalize(u)));
  return results
    .filter((r) => !covered.has(SGClassify.normalize(r.url)))
    .sort((a, b) => (b.info.qualities?.length || 0) - (a.info.qualities?.length || 0) || a.ts - b.ts);
}

// --- Gestionnaire -------------------------------------------------------------------------------
async function openManager(focus) {
  const existing = await browser.tabs.query({ url: MANAGER_URL });
  if (existing.length) {
    if (focus) await browser.tabs.update(existing[0].id, { active: true });
    return existing[0];
  }
  return browser.tabs.create({ url: MANAGER_URL, active: !!focus });
}

async function enqueue(job) {
  pendingJobs.push(job);
  const existing = await browser.tabs.query({ url: MANAGER_URL });
  if (existing.length) {
    browser.runtime.sendMessage({ cmd: 'jobsAvailable' }).catch(() => {});
  } else {
    await openManager(false);
  }
}

browser.runtime.onMessage.addListener((msg, sender) => {
  switch (msg && msg.cmd) {
    case 'detected':
      if (sender.tab) addStream(sender.tab.id, msg.stream);
      return;
    case 'getStreams':
      return getStreams(msg.tabId, msg.force);
    case 'download':
      return enqueue(msg.job).then(() => ({ ok: true }));
    case 'takeJobs':
      return Promise.resolve(pendingJobs.splice(0, pendingJobs.length));
    case 'setReferer':
      SGAnalyze.setReferer(msg.url, msg.referer);
      return Promise.resolve(true);
    case 'openManager':
      return openManager(true).then(() => true);
    default:
      return;
  }
});
