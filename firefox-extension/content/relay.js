/*
 * StreamGrab — relais (monde isolé) : reçoit les flux repérés par content/detector.js
 * (monde de la page) via window.postMessage et les transmet au background.
 */
(function () {
  'use strict';
  window.addEventListener('message', function (e) {
    if (e.source !== window || !e.data || e.data.source !== 'streamgrab-detector') return;
    var p = e.data.payload;
    if (!p || typeof p.url !== 'string') return;
    browser.runtime.sendMessage({ cmd: 'detected', stream: p }).catch(function () {});
  });
})();
