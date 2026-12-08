/*
 * StreamGrab — parseur DASH (MPD) + détection DRM.
 * Utilise DOMParser (disponible dans les pages d'extension et jsdom).
 * Script classique : expose globalThis.SGDash.
 *
 * Gère : SegmentTemplate ($Number$, $Time$, $RepresentationID$, $Bandwidth$, formats %0Nd)
 *        avec ou sans SegmentTimeline, SegmentList, SegmentBase / BaseURL seul.
 * Limite : seule la première Period est prise en compte ; les MPD "dynamic" (live) sont signalés.
 */
(function (root) {
  'use strict';

  function resolveUrl(u, base) {
    try { return new URL(u, base).toString(); } catch (e) { return u; }
  }

  function children(el, name) {
    var out = [];
    if (!el) return out;
    for (var i = 0; i < el.children.length; i++) {
      var c = el.children[i];
      if ((c.localName || c.nodeName) === name) out.push(c);
    }
    return out;
  }
  function child(el, name) { return children(el, name)[0] || null; }
  function attr(el, name) { return el && el.hasAttribute(name) ? el.getAttribute(name) : null; }

  /** Durée ISO 8601 (PT1H2M3.5S, P1DT2H) -> secondes. */
  function parseDuration(str) {
    if (!str) return 0;
    var m = /^P(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$/.exec(str.trim());
    if (!m) return 0;
    return (parseFloat(m[1] || 0) * 86400) + (parseFloat(m[2] || 0) * 3600) + (parseFloat(m[3] || 0) * 60) + parseFloat(m[4] || 0);
  }

  function baseUrlOf(el, parentBase) {
    var b = child(el, 'BaseURL');
    return b && b.textContent.trim() ? resolveUrl(b.textContent.trim(), parentBase) : parentBase;
  }

  function fillTemplate(tpl, vars) {
    return tpl.replace(/\$(RepresentationID|Number|Time|Bandwidth)(%0(\d+)d)?\$|\$\$/g, function (all, name, fmt, width) {
      if (all === '$$') return '$';
      var v = String(vars[name]);
      if (width) while (v.length < parseInt(width, 10)) v = '0' + v;
      return v;
    });
  }

  function parseRange(r) {
    if (!r) return null;
    var p = r.split('-');
    var start = parseInt(p[0], 10), end = parseInt(p[1], 10);
    return { offset: start, length: end - start + 1 };
  }

  var DRM_SCHEMES = /(edef8ba9-79d6-4ace-a3c8-27dcd51d21ed|9a04f079-9840-4286-ab92-e65be0885f95|94ce86fb-07ff-4f43-adb8-93d2fa968ca2|e2719d58-a985-b3c9-781a-b030af78d30e|1077efec-c0b2-4d02-ace3-3c1e52e2fb4b|clearkey|widevine|playready|fairplay)/i;

  /** true si un des éléments ContentProtection indique un système de DRM. */
  function hasDrm(el) {
    var cps = el.getElementsByTagName('ContentProtection');
    if (!cps.length) {
      // Namespace possibles (ex: <mpd:ContentProtection>)
      cps = el.getElementsByTagNameNS ? el.getElementsByTagNameNS('*', 'ContentProtection') : [];
    }
    for (var i = 0; i < cps.length; i++) {
      var scheme = (attr(cps[i], 'schemeIdUri') || '').toLowerCase();
      if (DRM_SCHEMES.test(scheme)) return true;
      // mp4protection seul = chiffrement CENC => nécessairement une clé DRM.
      if (scheme.indexOf('urn:mpeg:dash:mp4protection:2011') === 0) return true;
    }
    return false;
  }

  /** Calcule la liste des segments d'une Representation. */
  function buildSegments(rep, as, period, repBase, periodDuration) {
    var tpl = child(rep, 'SegmentTemplate') || child(as, 'SegmentTemplate') || child(period, 'SegmentTemplate');
    var list = child(rep, 'SegmentList') || child(as, 'SegmentList');
    var sbase = child(rep, 'SegmentBase') || child(as, 'SegmentBase');
    var id = attr(rep, 'id');
    var bandwidth = attr(rep, 'bandwidth');

    if (tpl) {
      // Héritage d'attributs : Representation > AdaptationSet > Period
      var tpls = [child(rep, 'SegmentTemplate'), child(as, 'SegmentTemplate'), child(period, 'SegmentTemplate')].filter(Boolean);
      var get = function (n) { for (var i = 0; i < tpls.length; i++) { var v = attr(tpls[i], n); if (v !== null) return v; } return null; };
      var timescale = parseInt(get('timescale') || '1', 10);
      var startNumber = parseInt(get('startNumber') || '1', 10);
      var mediaTpl = get('media');
      var initTpl = get('initialization');
      var timeline = null;
      for (var t = 0; t < tpls.length && !timeline; t++) timeline = child(tpls[t], 'SegmentTimeline');
      var init = initTpl ? { url: resolveUrl(fillTemplate(initTpl, { RepresentationID: id, Bandwidth: bandwidth, Number: startNumber, Time: 0 }), repBase) } : null;
      var segs = [];
      if (timeline) {
        var time = 0, number = startNumber;
        var ss = children(timeline, 'S');
        for (var s = 0; s < ss.length; s++) {
          if (attr(ss[s], 't') !== null) time = parseInt(attr(ss[s], 't'), 10);
          var d = parseInt(attr(ss[s], 'd'), 10);
          var r = parseInt(attr(ss[s], 'r') || '0', 10);
          if (r < 0) {
            var nextT = s + 1 < ss.length && attr(ss[s + 1], 't') !== null ? parseInt(attr(ss[s + 1], 't'), 10) : periodDuration * timescale;
            r = Math.max(0, Math.ceil((nextT - time) / d) - 1);
          }
          for (var k = 0; k <= r; k++) {
            segs.push({ url: resolveUrl(fillTemplate(mediaTpl, { RepresentationID: id, Bandwidth: bandwidth, Number: number, Time: time }), repBase), duration: d / timescale });
            time += d; number++;
          }
        }
      } else {
        var dur = parseInt(get('duration') || '0', 10);
        if (dur > 0 && periodDuration > 0) {
          var count = Math.ceil(periodDuration / (dur / timescale));
          for (var n = 0; n < count; n++) {
            segs.push({ url: resolveUrl(fillTemplate(mediaTpl, { RepresentationID: id, Bandwidth: bandwidth, Number: startNumber + n, Time: n * dur }), repBase), duration: dur / timescale });
          }
        }
      }
      return { init: init, segments: segs };
    }

    if (list) {
      var initEl = child(list, 'Initialization');
      var initL = initEl ? { url: resolveUrl(attr(initEl, 'sourceURL') || repBase, repBase), byterange: parseRange(attr(initEl, 'range')) } : null;
      var tsL = parseInt(attr(list, 'timescale') || '1', 10);
      var dL = parseInt(attr(list, 'duration') || '0', 10);
      var urls = children(list, 'SegmentURL').map(function (u) {
        return { url: resolveUrl(attr(u, 'media') || repBase, repBase), byterange: parseRange(attr(u, 'mediaRange')), duration: dL / tsL };
      });
      return { init: initL, segments: urls };
    }

    // SegmentBase ou BaseURL seul : un fichier unique (fMP4/WebM complet) téléchargé d'un bloc.
    void sbase;
    return { init: null, segments: [{ url: repBase, duration: periodDuration }] };
  }

  function langOf(as, rep) {
    return attr(rep, 'lang') || attr(as, 'lang') || null;
  }

  function labelOf(as) {
    var l = child(as, 'Label');
    return l ? l.textContent.trim() : null;
  }

  function parse(text, mpdUrl) {
    var doc = new DOMParser().parseFromString(text, 'application/xml');
    var mpd = doc.documentElement;
    if (!mpd || mpd.localName !== 'MPD') throw new Error('Pas un manifeste DASH (MPD)');
    var live = (attr(mpd, 'type') || 'static') === 'dynamic';
    var mpdBase = baseUrlOf(mpd, mpdUrl);
    var period = child(mpd, 'Period');
    if (!period) throw new Error('MPD sans Period');
    var duration = parseDuration(attr(period, 'duration')) || parseDuration(attr(mpd, 'mediaPresentationDuration'));
    var periodBase = baseUrlOf(period, mpdBase);
    var videos = [], audios = [], subtitles = [];
    var drm = hasDrm(mpd);

    children(period, 'AdaptationSet').forEach(function (as, asIndex) {
      var asBase = baseUrlOf(as, periodBase);
      var asMime = attr(as, 'mimeType') || '';
      var asType = attr(as, 'contentType') || asMime.split('/')[0];
      var asDrm = hasDrm(as);
      children(as, 'Representation').forEach(function (rep) {
        var mime = attr(rep, 'mimeType') || asMime;
        var type = asType || mime.split('/')[0];
        var codecs = attr(rep, 'codecs') || attr(as, 'codecs');
        if (!type && codecs) type = /^(avc|hev|hvc|vp0?9|av01)/.test(codecs) ? 'video' : /^(mp4a|ac-3|ec-3|opus)/.test(codecs) ? 'audio' : '';
        if (mime === 'text/vtt' || mime === 'application/ttml+xml' || type === 'text') type = 'text';
        var repBase = baseUrlOf(rep, asBase);
        var built = buildSegments(rep, as, period, repBase, duration);
        var track = {
          id: attr(rep, 'id'),
          adaptationSet: asIndex,
          bandwidth: parseInt(attr(rep, 'bandwidth') || '0', 10),
          width: parseInt(attr(rep, 'width') || attr(as, 'width') || '0', 10) || null,
          height: parseInt(attr(rep, 'height') || attr(as, 'height') || '0', 10) || null,
          frameRate: attr(rep, 'frameRate') || attr(as, 'frameRate'),
          codecs: codecs,
          mimeType: mime,
          language: langOf(as, rep),
          label: labelOf(as),
          channels: (function () { var c = child(rep, 'AudioChannelConfiguration') || child(as, 'AudioChannelConfiguration'); return c ? attr(c, 'value') : null; })(),
          drm: asDrm || hasDrm(rep),
          init: built.init,
          segments: built.segments
        };
        if (type === 'video') videos.push(track);
        else if (type === 'audio') audios.push(track);
        else if (type === 'text') subtitles.push(track);
      });
    });

    videos.sort(function (a, b) { return (b.height || 0) - (a.height || 0) || b.bandwidth - a.bandwidth; });
    audios.sort(function (a, b) { return b.bandwidth - a.bandwidth; });
    return {
      type: 'mpd',
      live: live,
      duration: duration,
      drm: drm || videos.some(function (v) { return v.drm; }),
      videos: videos,
      audios: audios,
      subtitles: subtitles
    };
  }

  /** Une piste audio par (langue, label, codec) : la meilleure qualité. */
  function distinctAudios(audios) {
    var best = {}, order = [];
    audios.forEach(function (a) {
      var k = (a.language || 'und') + '|' + (a.label || '') + '|' + (a.codecs || '').split('.')[0];
      if (!best[k]) { best[k] = a; order.push(k); } else if (a.bandwidth > best[k].bandwidth) best[k] = a;
    });
    return order.map(function (k) { return best[k]; });
  }

  var api = { parse: parse, parseDuration: parseDuration, fillTemplate: fillTemplate, distinctAudios: distinctAudios };
  root.SGDash = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
