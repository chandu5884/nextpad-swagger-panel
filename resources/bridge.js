// Connects the page to the plugin. Replaces fetch() so that Swagger UI's
// requests are sent by the plugin, which isn't subject to CORS, and so that
// relative $refs are read from disk.
(function () {
  'use strict';

  // Stands for the local disk. ".invalid" never resolves, so nothing sent to
  // it by mistake can leave the Mac.
  const LOCAL_ORIGIN = 'https://nextpad-local.invalid';

  const post = message => window.webkit.messageHandlers.swaggerPanel.postMessage(message);

  // "epoch" changes when a file is saved, so Swagger UI doesn't reuse old copies.
  function localUrl(path, epoch) {
    return `${LOCAL_ORIGIN}/${epoch}${path.split('/').map(encodeURIComponent).join('/')}`;
  }

  function toBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return btoa(s);
  }

  const fromBase64 = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));

  window.fetch = async function (input, init) {
    const request = typeof input === 'object' && 'url' in input ? input : {};
    const options = Object.assign({}, init);
    const url = new URL(request.url || String(input), document.baseURI);
    const method = String(options.method || request.method || 'GET').toUpperCase();
    let reply;

    if (url.origin === LOCAL_ORIGIN) {
      const path = decodeURIComponent(url.pathname).replace(/^\/\d+/, '');
      if (method !== 'GET' || !/\.(ya?ml|json)$/i.test(path)) {
        throw new TypeError('This spec has no full server address. Add one, for example http://localhost:8080, to send requests.');
      }
      reply = await post({ type: 'readFile', path });
    } else if (url.protocol === 'http:' || url.protocol === 'https:') {
      const headers = {};
      new Headers(options.headers || request.headers || {}).forEach((value, name) => { headers[name] = value; });
      // Headers drops names such as Cookie, which the plugin is able to send.
      if (options.headers && Object.getPrototypeOf(options.headers) === Object.prototype) {
        for (const name of Object.keys(options.headers)) headers[name.toLowerCase()] = String(options.headers[name]);
      }
      let body = null;
      if (options.body !== undefined && options.body !== null) {
        const encoded = new Response(options.body);
        const type = encoded.headers.get('content-type');
        // A multipart body is only readable with the boundary generated here.
        if (type && (!headers['content-type'] || options.body instanceof FormData)) headers['content-type'] = type;
        body = toBase64(await encoded.arrayBuffer());
      }
      reply = await post({ type: 'http', url: url.href, method, headers, body });
    } else {
      throw new TypeError(`Can't load ${url.protocol} addresses`);
    }

    if (reply.error) throw new TypeError(reply.error);
    const empty = [101, 204, 205, 304].includes(reply.status);
    const response = new Response(empty ? null : fromBase64(reply.body), { status: reply.status, headers: reply.headers });
    Object.defineProperty(response, 'url', { value: reply.url || url.href });
    return response;
  };

  window.PanelBridge = { post, localUrl };
})();
