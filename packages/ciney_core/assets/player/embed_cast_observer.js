(function () {
  'use strict';
  if (window === window.top || window.__cineyCastObserver ||
      /(^|\.)challenges\.cloudflare\.com$/i.test(location.hostname || '')) return;
  window.__cineyCastObserver = true;

  let stopped = false;
  const candidates = new Map();
  const emitted = new Set();
  const requests = new WeakMap();
  const maxManifest = 2 * 1024 * 1024;

  function httpUrl(value) {
    try {
      const url = new URL(value, location.href);
      return /^(https?:)$/.test(url.protocol) && !url.username && !url.password ? url.href : null;
    } catch (_) { return null; }
  }

  function safeHeaders(value) {
    const result = {};
    try {
      new Headers(value).forEach((v, k) => {
        const name = String(k || '').toLowerCase();
        if (name === 'authorization' || name.startsWith('x-')) {
          result[name] = String(v);
        }
      });
    } catch (_) {}
    return result;
  }

  function guessMime(url, declared) {
    const clean = String(declared || '').split(';')[0].trim().toLowerCase();
    if (clean === 'application/vnd.apple.mpegurl' || clean === 'application/x-mpegurl' || clean === 'hls') {
      return 'application/vnd.apple.mpegurl';
    }
    if (clean === 'video/mp4' || clean === 'video/webm' || clean === 'application/dash+xml') {
      return clean;
    }
    const lower = url.toLowerCase();
    if (/\.m3u8(?:[?#]|$)/i.test(lower)) return 'application/vnd.apple.mpegurl';
    if (/\.mpd(?:[?#]|$)/i.test(lower)) return 'application/dash+xml';
    if (/\.mp4(?:[?#]|$)/i.test(lower)) return 'video/mp4';
    if (/\.webm(?:[?#]|$)/i.test(lower)) return 'video/webm';
    return null;
  }

  function rememberManifest(url, text, requestHeaders) {
    if (stopped || typeof text !== 'string' || text.length > maxManifest ||
        !text.trimStart().startsWith('#EXTM3U')) return;
    const valid = httpUrl(url);
    if (!valid) return;
    const master = /#EXT-X-STREAM-INF:/.test(text);
    if (!master && !/#EXT-X-TARGETDURATION:/.test(text)) return;
    const duration = Array.from(text.matchAll(/#EXTINF:([\d.]+)/g))
      .reduce((sum, match) => sum + Number(match[1]), 0);
    if (!master && /#EXT-X-ENDLIST/.test(text) && duration < 180) return;
    if (candidates.size >= 24 && !candidates.has(valid)) return;
    candidates.set(valid, {
      url: valid,
      mimeType: 'application/vnd.apple.mpegurl',
      master: master,
      headers: requestHeaders || {}
    });
  }

  async function inspectResponse(response, url, requestHeaders) {
    if (!response.body || !response.body.getReader) return;
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let text = '';
    let bytes = 0;
    try {
      while (!stopped) {
        const chunk = await reader.read();
        if (chunk.done) break;
        bytes += chunk.value.byteLength;
        if (bytes > maxManifest) return;
        text += decoder.decode(chunk.value, { stream: true });
        if (text.length >= 16 && !text.trimStart().startsWith('#EXTM3U')) return;
      }
      rememberManifest(url, text + decoder.decode(), requestHeaders);
    } finally {
      reader.cancel().catch(() => {});
    }
  }

  const providerMenuPage = location.pathname === window.__cineyProviderPath &&
    /superflix|myembed|playerflix/i.test(location.hostname || '');

  const originalFetch = window.fetch;
  if (originalFetch && !providerMenuPage) {
    window.fetch = async function (input, options) {
      const response = await originalFetch.apply(this, arguments);
      try {
        const url = response.url || (typeof input === 'string' ? input : (input && input.url) || '');
        const type = response.headers.get('content-type') || '';
        const size = Number(response.headers.get('content-length') || 0);
        if (size <= maxManifest &&
            (/mpegurl|text\/|javascript|octet-stream/i.test(type) || /\.m3u8(?:[?#]|$)/i.test(url)) &&
            !/\.(?:ts|m4s|mp4|aac)(?:[?#]|$)/i.test(url)) {
          inspectResponse(
            response.clone(),
            url,
            safeHeaders((options && options.headers) || (input && input.headers))
          ).catch(() => {});
        }
      } catch (_) {}
      return response;
    };
  }

  const xhr = window.XMLHttpRequest && window.XMLHttpRequest.prototype;
  if (xhr && !providerMenuPage) {
    const open = xhr.open;
    const send = xhr.send;
    const setHeader = xhr.setRequestHeader;
    xhr.open = function (method, url) {
      requests.set(this, { url: url, headers: {} });
      return open.apply(this, arguments);
    };
    xhr.setRequestHeader = function (name, value) {
      const request = requests.get(this);
      if (request && /^(authorization|x-.+)$/i.test(String(name || ''))) {
        request.headers[String(name).toLowerCase()] = String(value);
      }
      return setHeader.apply(this, arguments);
    };
    xhr.send = function () {
      this.addEventListener('load', () => {
        const request = requests.get(this);
        if (!request) return;
        try {
          let text;
          if (!this.responseType || this.responseType === 'text') {
            text = this.responseText;
          } else if (this.responseType === 'arraybuffer' && this.response &&
                     this.response.byteLength <= maxManifest) {
            const prefix = new TextDecoder().decode(new Uint8Array(
              this.response, 0, Math.min(this.response.byteLength, 32)
            ));
            if (!prefix.trimStart().startsWith('#EXTM3U')) return;
            text = new TextDecoder().decode(this.response);
          } else {
            return;
          }
          rememberManifest(this.responseURL || request.url, text, request.headers);
        } catch (_) {}
      }, { once: true });
      return send.apply(this, arguments);
    };
  }

  function poll() {
    if (stopped) return;
    const videos = Array.from(document.querySelectorAll('video'));
    if (!videos.length) return;
    const content = videos.filter(v => !Number.isFinite(v.duration) || v.duration >= 180);
    if (!content.length) return;

    for (const video of content) {
      const url = httpUrl(video.currentSrc || video.src || '');
      if (!url) continue;
      const mime = guessMime(url, video.getAttribute && video.getAttribute('type'));
      if (mime && !candidates.has(url) && candidates.size < 24) {
        candidates.set(url, {
          url: url,
          mimeType: mime,
          master: mime === 'application/vnd.apple.mpegurl',
          headers: {}
        });
      }
    }

    if (content.some(v => Number.isFinite(v.duration) && v.duration >= 180) &&
        typeof window.jwplayer === 'function') {
      try {
        const item = window.jwplayer().getPlaylistItem();
        const sources = (item && item.sources) || (item && item.file ? [{ file: item.file, type: item.type }] : []);
        for (const source of sources) {
          const url = httpUrl(source.file);
          const mime = url && guessMime(url, source.type);
          if (url && mime && !candidates.has(url) && candidates.size < 24) {
            candidates.set(url, {
              url: url,
              mimeType: mime,
              master: mime === 'application/vnd.apple.mpegurl',
              headers: {}
            });
          }
        }
      } catch (_) {}
    }

    const best = Array.from(candidates.values()).sort((a, b) => {
      if (Number(b.master) !== Number(a.master)) return Number(b.master) - Number(a.master);
      const aHls = a.mimeType === 'application/vnd.apple.mpegurl' ? 1 : 0;
      const bHls = b.mimeType === 'application/vnd.apple.mpegurl' ? 1 : 0;
      return bHls - aHls;
    })[0];

    if (best && !emitted.has(best.url)) {
      emitted.add(best.url);
      try {
        PlayerBridge.postMessage(JSON.stringify({
          event: 'castMedia',
          url: best.url,
          mimeType: best.mimeType,
          referer: location.href,
          headers: best.headers
        }));
      } catch (_) {}
    }
  }

  const interval = setInterval(poll, 700);
  window.addEventListener('pagehide', () => {
    stopped = true;
    clearInterval(interval);
    candidates.clear();
  }, { once: true });
})();
