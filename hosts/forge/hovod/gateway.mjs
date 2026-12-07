// One loopback ingress for Tailscale Serve. Signed S3 paths keep both Host and
// path unchanged; the read-only website route exposes playback/ and settings/
// only. The website endpoint itself never listens outside loopback.
import http from 'node:http';
import { statfs } from 'node:fs/promises';
const apiPort = Number(process.env.HOVOD_API_PORT ?? 3905);
const s3Port = Number(process.env.HOVOD_S3_PORT ?? 3900);
const webPort = Number(process.env.HOVOD_WEB_PORT ?? 3902);
const port = Number(process.env.HOVOD_GATEWAY_PORT ?? 3910);
const bucket = process.env.S3_BUCKET;
const publicHost = new URL(process.env.APP_URL).host;
http.createServer(async (req, res) => {
  const rawPath = (req.url ?? '/').split('?')[0];
  let decoded;
  try { decoded = decodeURIComponent(rawPath); } catch { res.writeHead(400).end(); return; }
  if (decoded.includes('\\') || decoded.split('/').some(p => p === '.' || p === '..')) {
    res.writeHead(400).end(); return;
  }
  // Preserve working room on Forge's shared disk before accepting more media.
  // Retained objects also have a separate, enforced Garage bucket quota.
  if (req.method === 'PUT' && process.env.HOVOD_STATE) {
    try {
      const fs = await statfs(process.env.HOVOD_STATE);
      if (fs.bavail * fs.bsize < 40 * 1024 ** 3) { res.writeHead(507).end('Keep 40 GiB free on Forge'); return; }
    } catch { res.writeHead(503).end('Storage unavailable'); return; }
  }
  let targetPort = apiPort;
  let requestPath = req.url;
  const headers = {...req.headers};
  // Don't accept spoofed forwarded auth/routing headers from clients.
  delete headers['x-forwarded-host'];
  delete headers['x-forwarded-for'];
  delete headers['x-forwarded-proto'];
  if (decoded.startsWith('/vod/')) {
    if (!['GET', 'HEAD'].includes(req.method) ||
        !/^\/vod\/(playback|settings)\/[A-Za-z0-9_-]+\//.test(decoded)) {
      res.writeHead(403).end(); return;
    }
    targetPort = webPort;
    requestPath = req.url.slice('/vod'.length);
    headers.host = `${bucket}.web.hovod.invalid`;
  } else if (decoded === `/${bucket}` || decoded.startsWith(`/${bucket}/`)) {
    // Garage validates SigV4 on this endpoint. Anonymous GET is denied.
    if (!['GET', 'HEAD', 'PUT', 'OPTIONS'].includes(req.method)) { res.writeHead(405).end(); return; }
    targetPort = s3Port;
    headers.host = publicHost;
  }
  const upstream = http.request({host:'127.0.0.1', port:targetPort, method:req.method, path:requestPath, headers}, response => {
    res.writeHead(response.statusCode, response.headers);
    response.pipe(res);
  });
  upstream.on('error', () => { if (!res.headersSent) res.writeHead(502); res.end(); });
  req.on('aborted', () => upstream.destroy());
  res.on('close', () => upstream.destroy());
  req.pipe(upstream);
}).listen(port, '127.0.0.1', function () { console.log(`Hovod ingress on 127.0.0.1:${this.address().port}`); });
