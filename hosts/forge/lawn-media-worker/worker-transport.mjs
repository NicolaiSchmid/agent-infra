// Keep the canonical OAuth origin and signed S3 Host intact while connecting through
// Tower's private compose gateway. No MagicDNS or tailnet container privileges needed.
export function workerFetch(canonical, connect, fetchImpl = globalThis.fetch) {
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
    return fetchImpl(`${gateway.origin}${url.pathname}${url.search}`, {
      ...init,
      headers,
      redirect: "error",
    });
  };
}
