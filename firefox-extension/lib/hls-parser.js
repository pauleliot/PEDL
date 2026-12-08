/*
 * StreamGrab — parseur HLS (playlists master et media) + détection DRM.
 * Script classique : expose globalThis.SGHls.
 */
(function (root) {
  'use strict';

  function resolveUrl(u, base) {
    try { return new URL(u, base).toString(); } catch (e) { return u; }
  }

  /** Parse une liste d'attributs HLS : KEY=VALUE,KEY="valeur, avec virgule",... */
  function parseAttributes(str) {
    var attrs = {};
    var re = /([A-Z0-9-]+)=("[^"]*"|[^,]*)/g;
    var m;
    while ((m = re.exec(str)) !== null) {
      var v = m[2];
      if (v.charAt(0) === '"') v = v.slice(1, -1);
      attrs[m[1]] = v;
    }
    return attrs;
  }

  var DRM_KEYFORMATS = /(com\.apple\.streamingkeydelivery|com\.widevine|urn:uuid:edef8ba9|com\.microsoft\.playready|urn:uuid:9a04f079|com\.microsoft)/i;

  /** true si une ligne EXT-X-KEY / EXT-X-SESSION-KEY indique une DRM (pas un simple AES-128). */
  function isDrmKey(attrs) {
    var method = (attrs.METHOD || '').toUpperCase();
    if (!method || method === 'NONE') return false;
    if (method.indexOf('SAMPLE-AES') === 0) return true;
    if (attrs.KEYFORMAT && DRM_KEYFORMATS.test(attrs.KEYFORMAT)) return true;
    if (attrs.URI && /^skd:/i.test(attrs.URI)) return true;
    return false;
  }

  function isMaster(text) {
    return /#EXT-X-STREAM-INF/.test(text);
  }

  function parseMaster(text, baseUrl) {
    var lines = text.split(/\r?\n/);
    var variants = [];
    var media = [];
    var drm = false;
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (line.indexOf('#EXT-X-STREAM-INF:') === 0) {
        var a = parseAttributes(line.slice(18));
        var uri = null;
        for (var j = i + 1; j < lines.length; j++) {
          var next = lines[j].trim();
          if (next && next.charAt(0) !== '#') { uri = next; i = j; break; }
        }
        if (!uri) continue;
        var res = (a.RESOLUTION || '').split('x');
        variants.push({
          url: resolveUrl(uri, baseUrl),
          bandwidth: parseInt(a['AVERAGE-BANDWIDTH'] || a.BANDWIDTH || '0', 10),
          peakBandwidth: parseInt(a.BANDWIDTH || '0', 10),
          width: res.length === 2 ? parseInt(res[0], 10) : null,
          height: res.length === 2 ? parseInt(res[1], 10) : null,
          codecs: a.CODECS || null,
          frameRate: a['FRAME-RATE'] ? parseFloat(a['FRAME-RATE']) : null,
          audioGroup: a.AUDIO || null,
          subtitlesGroup: a.SUBTITLES || null
        });
      } else if (line.indexOf('#EXT-X-MEDIA:') === 0) {
        var m = parseAttributes(line.slice(13));
        media.push({
          type: (m.TYPE || '').toUpperCase(),
          groupId: m['GROUP-ID'] || null,
          name: m.NAME || m.LANGUAGE || 'Piste',
          language: m.LANGUAGE || null,
          default: m.DEFAULT === 'YES',
          autoselect: m.AUTOSELECT === 'YES',
          channels: m.CHANNELS || null,
          url: m.URI ? resolveUrl(m.URI, baseUrl) : null
        });
      } else if (line.indexOf('#EXT-X-SESSION-KEY:') === 0) {
        if (isDrmKey(parseAttributes(line.slice(19)))) drm = true;
      }
    }
    // Variantes "audio only" (sans résolution) à la fin, tri décroissant par débit.
    variants.sort(function (x, y) {
      var vx = x.height ? 1 : 0, vy = y.height ? 1 : 0;
      if (vx !== vy) return vy - vx;
      return (y.height || 0) - (x.height || 0) || y.bandwidth - x.bandwidth;
    });
    // Dédoublonnage des pistes audio : même langue + nom à travers plusieurs GROUP-ID.
    var audios = [], seenAudio = {};
    media.filter(function (x) { return x.type === 'AUDIO'; }).forEach(function (x) {
      var k = (x.language || '') + '|' + x.name + '|' + x.groupId;
      if (!seenAudio[k]) { seenAudio[k] = true; audios.push(x); }
    });
    return {
      type: 'master',
      variants: variants,
      audios: audios,
      subtitles: media.filter(function (x) { return x.type === 'SUBTITLES'; }),
      drm: drm
    };
  }

  function parseMedia(text, baseUrl) {
    var lines = text.split(/\r?\n/);
    var segments = [];
    var key = null;            // { method, uri, iv }
    var map = null;            // { url, byterange }
    var duration = 0;
    var segDuration = 0;
    var byterange = null;
    var lastByteEnd = 0;
    var mediaSequence = 0;
    var drm = false;
    var endList = false;
    var playlistType = null;
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (!line) continue;
      if (line.charAt(0) === '#') {
        if (line.indexOf('#EXTINF:') === 0) segDuration = parseFloat(line.slice(8));
        else if (line.indexOf('#EXT-X-MEDIA-SEQUENCE:') === 0) mediaSequence = parseInt(line.slice(22), 10) || 0;
        else if (line.indexOf('#EXT-X-KEY:') === 0) {
          var ka = parseAttributes(line.slice(11));
          if (isDrmKey(ka)) drm = true;
          var method = (ka.METHOD || 'NONE').toUpperCase();
          key = method === 'NONE' ? null : { method: method, uri: ka.URI ? resolveUrl(ka.URI, baseUrl) : null, iv: ka.IV || null };
        } else if (line.indexOf('#EXT-X-MAP:') === 0) {
          var ma = parseAttributes(line.slice(11));
          map = { url: resolveUrl(ma.URI, baseUrl), byterange: ma.BYTERANGE ? parseByteRange(ma.BYTERANGE, 0) : null };
        } else if (line.indexOf('#EXT-X-BYTERANGE:') === 0) {
          byterange = parseByteRange(line.slice(17), lastByteEnd);
        } else if (line.indexOf('#EXT-X-ENDLIST') === 0) endList = true;
        else if (line.indexOf('#EXT-X-PLAYLIST-TYPE:') === 0) playlistType = line.slice(21).trim();
        continue;
      }
      var seg = {
        url: resolveUrl(line, baseUrl),
        duration: segDuration,
        sequence: mediaSequence + segments.length,
        key: key,
        map: map,
        byterange: byterange
      };
      if (byterange) lastByteEnd = byterange.offset + byterange.length;
      segments.push(seg);
      duration += segDuration;
      segDuration = 0;
      byterange = null;
    }
    return {
      type: 'media',
      segments: segments,
      duration: duration,
      drm: drm,
      live: !endList && playlistType !== 'VOD',
      encrypted: segments.some(function (s) { return s.key && s.key.method === 'AES-128'; })
    };
  }

  function parseByteRange(str, defaultOffset) {
    var parts = str.replace(/"/g, '').split('@');
    var length = parseInt(parts[0], 10);
    var offset = parts.length > 1 ? parseInt(parts[1], 10) : defaultOffset;
    return { offset: offset, length: length };
  }

  /** IV par défaut HLS : numéro de séquence sur 16 octets big-endian. */
  function ivFor(segment) {
    var iv = new Uint8Array(16);
    if (segment.key && segment.key.iv) {
      var hex = segment.key.iv.replace(/^0x/i, '').padStart(32, '0');
      for (var i = 0; i < 16; i++) iv[i] = parseInt(hex.substr(i * 2, 2), 16);
    } else {
      var n = segment.sequence;
      for (var j = 15; j >= 12 && n > 0; j--) { iv[j] = n & 0xff; n = Math.floor(n / 256); }
    }
    return iv;
  }

  function parse(text, baseUrl) {
    if (!/^\s*#EXTM3U/.test(text)) throw new Error('Pas une playlist HLS (#EXTM3U manquant)');
    return isMaster(text) ? parseMaster(text, baseUrl) : parseMedia(text, baseUrl);
  }

  var api = {
    parse: parse, parseMaster: parseMaster, parseMedia: parseMedia,
    parseAttributes: parseAttributes, isDrmKey: isDrmKey, ivFor: ivFor
  };
  root.SGHls = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
