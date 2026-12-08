/*
 * StreamGrab — classification des URLs/Content-Types de flux vidéo.
 * Fichier partagé : utilisé par le détecteur injecté (Firefox + iOS) et le background Firefox.
 * Script "classique" (pas de module) : expose globalThis.SGClassify, et module.exports pour les tests.
 */
(function (root) {
  'use strict';

  var HLS_CT = /(application\/(x-)?mpegurl|application\/vnd\.apple\.mpegurl|audio\/(x-)?mpegurl)/i;
  var DASH_CT = /application\/dash\+xml/i;
  var VIDEO_CT = /^video\/(mp4|webm|quicktime|x-m4v|x-matroska|ogg)/i;

  var HLS_EXT = /\.m3u8?(\?|#|$)/i;
  var DASH_EXT = /\.mpd(\?|#|$)/i;
  var VIDEO_EXT = /\.(mp4|m4v|webm|mov|mkv|ogv)(\?|#|$)/i;
  // Segments / fragments : jamais proposés comme flux à part entière.
  var SEGMENT_EXT = /\.(ts|m4s|m4f|aac|cmfv|cmfa|vtt|webvtt|key|init|mp4a)(\?|#|$)/i;
  var SEGMENT_HINT = /([?&](range|bytes|byterange)=\d)|(\/(seg|segment|chunk|frag|fragment)[-_]?\d+)|(\/range\/\d+-\d+)/i;

  function stripHash(u) {
    var i = u.indexOf('#');
    return i >= 0 ? u.slice(0, i) : u;
  }

  /**
   * @param {string} url
   * @param {string=} contentType
   * @returns {'hls'|'dash'|'progressive'|null}
   */
  function classify(url, contentType) {
    if (!url || typeof url !== 'string') return null;
    if (/^(blob|data|about|javascript|chrome|moz-extension|safari-extension):/i.test(url)) return null;
    var ct = (contentType || '').split(';')[0].trim();
    var path = stripHash(url);

    if (ct) {
      if (HLS_CT.test(ct)) return 'hls';
      if (DASH_CT.test(ct)) return 'dash';
      if (VIDEO_CT.test(ct)) {
        if (SEGMENT_EXT.test(path) || SEGMENT_HINT.test(path)) return null;
        return 'progressive';
      }
    }
    if (HLS_EXT.test(path)) return 'hls';
    if (DASH_EXT.test(path)) return 'dash';
    if (SEGMENT_EXT.test(path) || SEGMENT_HINT.test(path)) return null;
    if (VIDEO_EXT.test(path)) return 'progressive';
    return null;
  }

  /** URL normalisée pour le dédoublonnage (sans hash, paramètres triés). */
  function normalize(url) {
    try {
      var u = new URL(url);
      u.hash = '';
      var params = Array.from(u.searchParams.entries()).sort(function (a, b) {
        return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0;
      });
      u.search = '';
      params.forEach(function (p) { u.searchParams.append(p[0], p[1]); });
      return u.toString();
    } catch (e) {
      return stripHash(url);
    }
  }

  var api = { classify: classify, normalize: normalize };
  root.SGClassify = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
