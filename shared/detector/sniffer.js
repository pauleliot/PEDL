/*
 * StreamGrab — détecteur de flux injecté dans le contexte de la page (monde "MAIN").
 * Requiert SGClassify (classify.js concaténé avant ce fichier par tools/sync-shared.mjs).
 *
 * Sources surveillées :
 *  - fetch() et XMLHttpRequest (URL + Content-Type de la réponse)
 *  - HTMLMediaElement.src / <source src> / attribut poster
 *  - performance.getEntriesByType('resource') (requêtes déjà parties avant l'injection)
 *  - MutationObserver pour les <video>/<audio> ajoutés dynamiquement
 *
 * Transport :
 *  - iOS (WKWebView)  : window.webkit.messageHandlers.streamgrab.postMessage(payload)
 *  - Firefox          : window.postMessage({ source: 'streamgrab-detector', payload }, '*')
 *                       relayé par content/relay.js (monde isolé) vers le background.
 */
(function () {
  'use strict';
  if (window.__streamgrabInstalled) return;
  window.__streamgrabInstalled = true;

  var C = window.SGClassify;
  if (!C) return;

  var seen = Object.create(null);

  function absolute(u) {
    try { return new URL(u, document.baseURI).toString(); } catch (e) { return null; }
  }

  function findPoster() {
    var v = document.querySelector('video[poster]');
    if (v) return absolute(v.getAttribute('poster'));
    var og = document.querySelector('meta[property="og:image"]');
    return og ? absolute(og.getAttribute('content')) : null;
  }

  function pageTitle() {
    var og = document.querySelector('meta[property="og:title"]');
    var t = (og && og.getAttribute('content')) || document.title || '';
    try { if (window.top !== window && window.top.document.title) t = window.top.document.title; } catch (e) { /* cross-origin */ }
    return t.trim();
  }

  function send(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.streamgrab) {
        window.webkit.messageHandlers.streamgrab.postMessage(payload);
        return;
      }
    } catch (e) { /* ignore */ }
    try { window.postMessage({ source: 'streamgrab-detector', payload: payload }, '*'); } catch (e) { /* ignore */ }
  }

  function report(rawUrl, contentType, via) {
    var url = absolute(rawUrl);
    if (!url) return;
    var kind = C.classify(url, contentType);
    if (!kind) return;
    var key = C.normalize(url);
    if (seen[key]) return;
    seen[key] = true;
    var topUrl = location.href;
    try { topUrl = window.top.location.href; } catch (e) { /* cross-origin iframe */ }
    send({
      url: url,
      kind: kind,
      contentType: contentType || null,
      via: via,
      pageUrl: topUrl,
      frameUrl: location.href,
      title: pageTitle(),
      poster: findPoster(),
      userAgent: navigator.userAgent,
      ts: Date.now()
    });
  }

  // --- fetch ---------------------------------------------------------------
  var origFetch = window.fetch;
  if (typeof origFetch === 'function') {
    window.fetch = function (input, init) {
      var url = typeof input === 'string' ? input : (input && (input.url || String(input)));
      var p = origFetch.apply(this, arguments);
      try {
        report(url, null, 'fetch');
        p.then(function (res) {
          try { report(res.url || url, res.headers.get('content-type'), 'fetch'); } catch (e) { /* ignore */ }
        }, function () {});
      } catch (e) { /* ignore */ }
      return p;
    };
  }

  // --- XMLHttpRequest ------------------------------------------------------
  var XHR = window.XMLHttpRequest;
  if (XHR && XHR.prototype) {
    var origOpen = XHR.prototype.open;
    XHR.prototype.open = function (method, url) {
      try {
        this.__sgUrl = url;
        report(url, null, 'xhr');
        this.addEventListener('readystatechange', function () {
          if (this.readyState === 2) {
            try { report(this.responseURL || this.__sgUrl, this.getResponseHeader('content-type'), 'xhr'); } catch (e) { /* ignore */ }
          }
        });
      } catch (e) { /* ignore */ }
      return origOpen.apply(this, arguments);
    };
  }

  // --- éléments média ------------------------------------------------------
  function scanMedia(el) {
    if (!el) return;
    if (el.currentSrc) report(el.currentSrc, null, 'media');
    if (el.src) report(el.src, null, 'media');
    var sources = el.querySelectorAll ? el.querySelectorAll('source[src]') : [];
    for (var i = 0; i < sources.length; i++) report(sources[i].src, sources[i].type || null, 'source');
  }

  function scanDocument() {
    var media = document.querySelectorAll('video, audio');
    for (var i = 0; i < media.length; i++) scanMedia(media[i]);
    try {
      var entries = performance.getEntriesByType('resource');
      for (var j = 0; j < entries.length; j++) report(entries[j].name, null, 'perf');
    } catch (e) { /* ignore */ }
  }

  var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
  if (srcDesc && srcDesc.set) {
    Object.defineProperty(HTMLMediaElement.prototype, 'src', {
      configurable: true,
      enumerable: srcDesc.enumerable,
      get: srcDesc.get,
      set: function (v) {
        try { report(v, null, 'media'); } catch (e) { /* ignore */ }
        return srcDesc.set.call(this, v);
      }
    });
  }

  document.addEventListener('loadstart', function (e) {
    if (e.target && (e.target.tagName === 'VIDEO' || e.target.tagName === 'AUDIO')) scanMedia(e.target);
  }, true);

  function startObserver() {
    try {
      new MutationObserver(function (muts) {
        for (var i = 0; i < muts.length; i++) {
          var m = muts[i];
          if (m.type === 'attributes') { scanMedia(m.target.closest ? (m.target.closest('video,audio') || m.target) : m.target); continue; }
          for (var k = 0; k < m.addedNodes.length; k++) {
            var n = m.addedNodes[k];
            if (n.nodeType !== 1) continue;
            if (n.tagName === 'VIDEO' || n.tagName === 'AUDIO') scanMedia(n);
            else if (n.querySelectorAll) {
              var inner = n.querySelectorAll('video, audio');
              for (var x = 0; x < inner.length; x++) scanMedia(inner[x]);
            }
          }
        }
      }).observe(document.documentElement || document, {
        childList: true, subtree: true, attributes: true, attributeFilter: ['src']
      });
    } catch (e) { /* ignore */ }
  }

  if (document.documentElement) startObserver();
  else document.addEventListener('readystatechange', startObserver, { once: true });

  document.addEventListener('DOMContentLoaded', scanDocument);
  window.addEventListener('load', scanDocument);
  setInterval(scanDocument, 4000);
})();
