import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

// Node fetch discards a custom Host header. Use native HTTP only for the explicit
// private transport so OAuth's canonical origin and S3's signed Host survive.
function gatewayFetch(url, init) {
  let body = init.body;
  if (body instanceof URLSearchParams) {
    body = body.toString();
    if (!init.headers.has("Content-Type"))
      init.headers.set("Content-Type", "application/x-www-form-urlencoded;charset=UTF-8");
  }
  return new Promise((resolve, reject) => {
    const request = (new URL(url).protocol === "https:" ? httpsRequest : httpRequest)(
      url,
      { method: init.method, headers: Object.fromEntries(init.headers), signal: init.signal },
      (response) => {
        const status = response.statusCode;
        if ([301, 302, 303, 307, 308].includes(status)) {
          response.resume();
          reject(new Error("Private worker transport refuses redirects"));
          return;
        }
        const headers = new Headers();
        for (let i = 0; i < response.rawHeaders.length; i += 2)
          headers.append(response.rawHeaders[i], response.rawHeaders[i + 1]);
        const empty = init.method === "HEAD" || [204, 205, 304].includes(status);
        if (empty) response.resume();
        resolve(new Response(empty ? null : Readable.toWeb(response), { status, headers }));
      },
    );
    request.on("error", reject);
    if (body == null || typeof body === "string" || ArrayBuffer.isView(body))
      request.end(body);
    else
      pipeline(Readable.from(body), request).catch(reject);
  });
}

// No MagicDNS or tailnet container privileges needed. External origins retain
// normal fetch behavior; the private hop never follows redirects.
export function workerFetch(canonical, connect, fetchImpl = globalThis.fetch, privateFetch = gatewayFetch) {
  const origin = new URL(canonical).origin;
  if (!connect) return fetchImpl;
  const gateway = new URL(connect);
  if (
    !["http:", "https:"].includes(gateway.protocol) ||
    gateway.username ||
    gateway.password ||
    gateway.pathname !== "/" ||
    gateway.search ||
    gateway.hash
  )
    throw new Error("--connect-url must be a gateway origin without credentials or path");
  return (input, init = {}) => {
    const url = new URL(input);
    if (url.origin !== origin) return fetchImpl(input, init);
    const headers = new Headers(init.headers);
    headers.set("Host", url.host);
    return privateFetch(`${gateway.origin}${url.pathname}${url.search}`, {
      ...init,
      headers,
      redirect: "error",
    });
  };
}
