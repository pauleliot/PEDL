/*
 * StreamGrab — analyse d'un flux détecté : télécharge le manifeste, en extrait
 * qualités, pistes audio, durée, DRM. Résultat normalisé consommé par le popup et le gestionnaire.
 */
/* global SGHls, SGDash */
(function (root) {
  'use strict';

  var EXT_ORIGIN = browser.runtime.getURL('');
  // host -> referer à injecter dans les requêtes émises par l'extension.
  var refererByHost = new Map();

  function setReferer(url, referer) {
    try { if (referer) refererByHost.set(new URL(url).host, referer); } catch (e) { /* ignore */ }
  }

  browser.webRequest.onBeforeSendHeaders.addListener(function (details) {
    var origin = details.originUrl || details.documentUrl || '';
    if (origin.indexOf(EXT_ORIGIN) !== 0) return {};
    var host;
    try { host = new URL(details.url).host; } catch (e) { return {}; }
    var ref = refererByHost.get(host);
    if (!ref) return {};
    var headers = details.requestHeaders.filter(function (h) { return h.name.toLowerCase() !== 'referer'; });
    headers.push({ name: 'Referer', value: ref });
    return { requestHeaders: headers };
  }, { urls: ['<all_urls>'] }, ['blocking', 'requestHeaders']);

  async function fetchText(url, referer) {
    setReferer(url, referer);
    var res = await fetch(url, { credentials: 'include', cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status + ' sur ' + url);
    return { text: await res.text(), url: res.url || url };
  }

  function fmtRate(bps) {
    if (!bps) return '';
    return bps >= 1e6 ? (bps / 1e6).toFixed(1) + ' Mb/s' : Math.round(bps / 1e3) + ' kb/s';
  }

  function qualityLabel(height, bandwidth, codecs) {
    var parts = [];
    parts.push(height ? height + 'p' : (codecs && !/avc|hev|hvc|vp|av01/.test(codecs) ? 'Audio seul' : 'Qualité'));
    if (bandwidth) parts.push(fmtRate(bandwidth));
    return parts.join(' · ');
  }

  function audioLabel(a) {
    var l = a.name || a.label || a.language || 'Piste';
    if (a.language && l.toLowerCase().indexOf(a.language.toLowerCase()) < 0) l += ' (' + a.language + ')';
    if (a.channels && /^[6-8]/.test(String(a.channels))) l += ' · 5.1';
    return l;
  }

  async function analyzeHls(stream) {
    var first = await fetchText(stream.url, stream.pageUrl);
    var parsed = SGHls.parse(first.text, first.url);
    var info = { kind: 'hls', qualities: [], audios: [], drm: parsed.drm, live: false, duration: 0, subtitles: [] };
    var mediaUrl;
    if (parsed.type === 'master') {
      info.qualities = parsed.variants.map(function (v, i) {
        return {
          id: 'v' + i, label: qualityLabel(v.height, v.bandwidth, v.codecs), height: v.height, bandwidth: v.bandwidth,
          codecs: v.codecs, url: v.url, audioGroup: v.audioGroup
        };
      });
      var seen = {};
      parsed.audios.forEach(function (a) {
        var key = (a.language || '') + '|' + a.name;
        if (seen[key]) return;
        seen[key] = true;
        info.audios.push({ id: 'a' + info.audios.length, label: audioLabel(a), language: a.language, name: a.name, default: a.default, hasUrl: !!a.url });
      });
      info.renditions = parsed.audios; // toutes les renditions (tous groupes) pour le gestionnaire
      info.subtitles = parsed.subtitles.map(function (s) { return { label: s.name, language: s.language }; });
      info.variantUrls = parsed.variants.map(function (v) { return v.url; });
      // On lit la plus petite variante pour connaître durée / DRM / live.
      var smallest = parsed.variants.slice().sort(function (a, b) { return a.bandwidth - b.bandwidth; })[0];
      mediaUrl = smallest && smallest.url;
    } else {
      info.qualities = [{ id: 'v0', label: 'Source', url: first.url, bandwidth: 0 }];
      info.duration = parsed.duration;
      info.drm = info.drm || parsed.drm;
      info.live = parsed.live;
    }
    if (mediaUrl) {
      try {
        var media = await fetchText(mediaUrl, stream.pageUrl);
        var mp = SGHls.parse(media.text, media.url);
        info.duration = mp.duration;
        info.drm = info.drm || mp.drm;
        info.live = mp.live;
      } catch (e) { /* durée inconnue */ }
    }
    info.qualities.forEach(function (q) { if (q.bandwidth && info.duration) q.estSize = q.bandwidth * info.duration / 8; });
    return info;
  }

  async function analyzeDash(stream) {
    var r = await fetchText(stream.url, stream.pageUrl);
    var mpd = SGDash.parse(r.text, r.url);
    var videos = mpd.videos.filter(function (v) { return !v.drm; });
    var audios = SGDash.distinctAudios(mpd.audios.filter(function (a) { return !a.drm; }));
    var bestAudio = audios.reduce(function (m, a) { return Math.max(m, a.bandwidth); }, 0);
    return {
      kind: 'dash',
      drm: mpd.drm,
      live: mpd.live,
      duration: mpd.duration,
      qualities: videos.map(function (v, i) {
        return {
          id: 'v' + i, label: qualityLabel(v.height, v.bandwidth, v.codecs) + (/webm/.test(v.mimeType) ? ' · WebM' : ''),
          height: v.height, bandwidth: v.bandwidth, codecs: v.codecs, track: v,
          estSize: mpd.duration ? (v.bandwidth + bestAudio) * mpd.duration / 8 : null
        };
      }),
      audios: audios.map(function (a, i) {
        return { id: 'a' + i, label: audioLabel(a), language: a.language, track: a, default: i === 0 };
      }),
      subtitles: []
    };
  }

  async function analyzeProgressive(stream) {
    var size = null, type = stream.contentType;
    try {
      setReferer(stream.url, stream.pageUrl);
      var res = await fetch(stream.url, { method: 'HEAD', credentials: 'include' });
      size = parseInt(res.headers.get('content-length') || '', 10) || null;
      type = res.headers.get('content-type') || type;
    } catch (e) { /* HEAD refusé : pas grave */ }
    var ext = (/\.(mp4|m4v|webm|mov|mkv|ogv)(\?|$)/i.exec(stream.url) || [])[1] || (type && /webm/.test(type) ? 'webm' : 'mp4');
    return {
      kind: 'progressive', drm: false, live: false, duration: 0, audios: [], subtitles: [],
      qualities: [{ id: 'v0', label: 'Fichier ' + ext.toUpperCase(), url: stream.url, estSize: size, ext: ext }]
    };
  }

  async function analyze(stream) {
    try {
      if (stream.kind === 'hls') return await analyzeHls(stream);
      if (stream.kind === 'dash') return await analyzeDash(stream);
      return await analyzeProgressive(stream);
    } catch (e) {
      return { kind: stream.kind, error: String(e && e.message || e), qualities: [], audios: [], subtitles: [] };
    }
  }

  root.SGAnalyze = { analyze: analyze, setReferer: setReferer };
})(globalThis);
