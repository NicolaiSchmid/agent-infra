#!/usr/bin/env node
// OAuth-only machine worker. No Convex SDK, admin key, or S3 credentials.
import { readFile, writeFile, mkdir, rename, chmod, rm, stat, readdir } from "node:fs/promises";
import { createReadStream, createWriteStream } from "node:fs";
import { pipeline } from "node:stream/promises";
import { Readable } from "node:stream";
import { tmpdir, hostname, homedir } from "node:os";
import path from "node:path";
import { mkdtemp } from "node:fs/promises";
import { renderGrid } from "./grid-render.mjs";
import { LADDER, probe, encode } from "./proxy-encode.mjs";
import { workerFetch } from "./worker-transport.mjs";
import { acquireCredentialLock } from "./credential-lock.mjs";
const argv = process.argv.slice(2);
const option = (name, fallback) => (argv.includes(name) ? argv[argv.indexOf(name) + 1] : fallback);
const origin = option("--url", process.env.LAWN)?.replace(/\/$/, "");
const credentials = path.resolve(
  option(
    "--credentials",
    process.env.LAWN_PROXY_CREDENTIALS || path.join(homedir(), ".config/lawn/proxy-oauth.json"),
  ),
);
const encoder = option("--encoder", process.platform === "darwin" ? "videotoolbox" : "software");
const once = argv.includes("--once");
const maxJobs = Number(option("--max-jobs", once ? "1" : "Infinity"));
const types = option("--types", "media.review,media.proxy,media.thumbnails").split(",");
if (types.some((t) => !["media.proxy", "media.review", "media.thumbnails"].includes(t)))
  throw new Error("Unsupported worker type");
const workerId = option("--worker-id", hostname());
const fallbackAfterSeconds = Number(option("--fallback-after", "0"));
if (
  !Number.isSafeInteger(fallbackAfterSeconds) ||
  fallbackAfterSeconds < 0 ||
  fallbackAfterSeconds > 86400
)
  throw new Error("--fallback-after must be an integer from 0 to 86400 seconds");
if (!origin || !["software", "videotoolbox"].includes(encoder) || !(maxJobs > 0))
  throw new Error(
    "Usage: proxy-worker.mjs --url <Convex HTTP origin> [--login] [--encoder software|videotoolbox] [--once] [--max-jobs N]",
  );
const parsedOrigin = new URL(origin);
if (
  parsedOrigin.protocol !== "https:" &&
  !["localhost", "127.0.0.1", "[::1]"].includes(parsedOrigin.hostname)
)
  throw new Error("OAuth requires HTTPS outside loopback");
const fetch = workerFetch(origin, option("--connect-url", process.env.LAWN_CONNECT_URL));
const delay = (ms) => new Promise((r) => setTimeout(r, ms));
async function save(state) {
  await mkdir(path.dirname(credentials), { recursive: true, mode: 0o700 });
  const temp = `${credentials}.${process.pid}.tmp`;
  await writeFile(temp, JSON.stringify(state), { mode: 0o600 });
  await chmod(temp, 0o600);
  await rename(temp, credentials);
}
async function oauth(endpoint, body) {
  const r = await fetch(`${origin}/oauth/${endpoint}`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams(body),
  });
  return { ok: r.ok, data: await r.json() };
}
let state;
async function login() {
  const r = await fetch(`${origin}/oauth/register`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      client_name: `Lawn browser proxy worker (${workerId})`,
      grant_types: ["urn:ietf:params:oauth:grant-type:device_code", "refresh_token"],
    }),
  });
  const client = await r.json();
  if (!r.ok) throw new Error(`OAuth registration failed: ${client.error}`);
  const { ok, data: d } = await oauth("device_authorization", {
    client_id: client.client_id,
    scope: [
      ...new Set(types.map((t) => (t === "media.review" ? "media:review" : "media:proxy"))),
    ].join(" "),
  });
  if (!ok) throw new Error(`Device request failed: ${d.error}`);
  console.log(
    `Approve this worker for ONE team: ${d.verification_uri_complete || d.verification_uri}\nCode: ${d.user_code}`,
  );
  let interval = (d.interval || 5) * 1000;
  const deadline = Date.now() + d.expires_in * 1000;
  while (Date.now() < deadline) {
    await delay(interval);
    const result = await oauth("token", {
      client_id: client.client_id,
      grant_type: "urn:ietf:params:oauth:grant-type:device_code",
      device_code: d.device_code,
    });
    if (result.ok) {
      state = {
        origin,
        clientId: client.client_id,
        ...result.data,
        expiresAt: Date.now() + result.data.expires_in * 1000,
      };
      await save(state);
      console.log(`OAuth grant saved to ${credentials} (0600)`);
      return;
    }
    if (result.data.error === "slow_down") interval += 5000;
    else if (result.data.error !== "authorization_pending")
      throw new Error(`OAuth authorization failed: ${result.data.error}`);
  }
  throw new Error("Device authorization expired");
}
// Lock prevents concurrent refresh-token rotation by two processes using one credential file.
await mkdir(path.dirname(credentials), { recursive: true, mode: 0o700 });
const releaseLock = await acquireCredentialLock(`${credentials}.lock`);
let stopping = false,
  activeController;
for (const signal of ["SIGTERM", "SIGINT"])
  process.on(signal, () => {
    stopping = true;
    activeController?.abort();
  });
try {
  if (argv.includes("--login")) {
    await login();
    if (!argv.includes("--run")) process.exitCode = 0;
  }
  if (!argv.includes("--login") || argv.includes("--run")) {
    state ||= JSON.parse(await readFile(credentials, "utf8"));
    await chmod(credentials, 0o600);
    if (state.origin !== origin)
      throw new Error("Credential origin differs; authorize this server with --login");
    let refreshing;
    async function access(force = false) {
      if (!force && state.expiresAt > Date.now() + 60000) return state.access_token;
      refreshing ||= (async () => {
        const r = await oauth("token", {
          client_id: state.clientId,
          grant_type: "refresh_token",
          refresh_token: state.refresh_token,
        });
        if (!r.ok) throw new Error(`OAuth refresh failed: ${r.data.error}; reconnect with --login`);
        state = { ...state, ...r.data, expiresAt: Date.now() + r.data.expires_in * 1000 };
        await save(state);
        return state.access_token;
      })().finally(() => {
        refreshing = undefined;
      });
      return refreshing;
    }
    async function api(endpoint, body, retry = true) {
      const token = await access();
      const r = await fetch(`${origin}/api/v1/media-worker/${endpoint}`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(30000),
      });
      if (r.status === 401 && retry) {
        await access(true);
        return api(endpoint, body, false);
      }
      if (r.status === 204) return null;
      const result = await r.json();
      if (!r.ok) throw new Error(`${r.status} ${result.error?.code}: ${result.error?.message}`);
      return result;
    }
    let completed = 0,
      failures = 0;
    for (let claimed = 0; claimed < maxJobs && !stopping; ) {
      const job = await api("claim", {
        workerId,
        fallbackAfterSeconds,
        types,
      });
      if (!job) {
        if (once || Number.isFinite(maxJobs)) break;
        await delay(5000);
        continue;
      }
      claimed++;
      const dir = await mkdtemp(path.join(tmpdir(), "lawn-proxy-"));
      const controller = new AbortController();
      activeController = controller;
      let step = "downloading",
        heartbeatError;
      const lease = { workerId, leaseToken: job.leaseToken };
      const endpoint = `jobs/${job.jobId}`;
      let beating = false;
      const timer = setInterval(async () => {
        if (beating) return;
        beating = true;
        try {
          await api(`${endpoint}/heartbeat`, { ...lease, step });
        } catch (e) {
          heartbeatError = e;
          controller.abort();
        } finally {
          beating = false;
        }
      }, 20000);
      try {
        const input = path.join(dir, "source.mp4");
        let source;
        if (!["media.proxy", "media.review", "media.thumbnails"].includes(job.type))
          throw new Error(`Unsupported job type ${job.type}`);
        const reviewLadder = [
          { rung: "poster" },
          { ...LADDER[0], bitrate: "200k", maxrate: "250k", bufsize: "500k", audioBitrate: "48k" },
          { ...LADDER[1], bitrate: "1000k" },
          { rung: "storyboard" },
          { rung: "480p", height: 480, bitrate: "1800k", maxrate: "2400k", bufsize: "4800k" },
          LADDER[2],
          LADDER[3],
          { rung: "1440p", height: 1440, bitrate: "10M", maxrate: "14M", bufsize: "28M" },
          { rung: "2160p", height: 2160, bitrate: "20M", maxrate: "28M", bufsize: "56M" },
          { rung: "4320p", height: 4320, bitrate: "40M", maxrate: "56M", bufsize: "112M" },
        ];
        for (const rung of (job.type === "media.thumbnails"
          ? [{ rung: "thumbnail" }, { rung: "storyboard" }]
          : job.type === "media.review"
            ? reviewLadder
            : LADDER
        ).filter((r) => job.rungs.includes(r.rung))) {
          step = `transcoding_${rung.rung}`;
          const urls = await api(`${endpoint}/outputs/${rung.rung}/urls`, lease);
          if (urls.skip) continue;
          if (!source) {
            const response = await fetch(urls.sourceUrl, { signal: controller.signal });
            if (!response.ok || !response.body)
              throw new Error(`Source download HTTP ${response.status}`);
            await pipeline(Readable.fromWeb(response.body), createWriteStream(input), {
              signal: controller.signal,
            });
            source = await probe(input, process.env.FFPROBE, controller.signal);
          }
          if (rung.rung !== "240p" && rung.height > Math.min(source.width, source.height)) {
            await api(`${endpoint}/outputs/${rung.rung}/skip`, lease);
            continue;
          }
          const outputDir = path.join(dir, rung.rung);
          await mkdir(outputDir);
          const output = path.join(outputDir, "index.m3u8");
          const start = Date.now();
          const grid = ["poster", "thumbnail", "storyboard"].includes(rung.rung)
            ? await renderGrid(
                source,
                input,
                outputDir,
                rung.rung === "thumbnail" ? "poster" : rung.rung,
                controller.signal,
              )
            : null;
          const result = grid
            ? { video: { width: grid.width, height: grid.height } }
            : await encode(source, rung, input, output, {
                encoder,
                signal: controller.signal,
              });
          step = `uploading_${rung.rung}`;
          const names = (await readdir(outputDir)).filter(
            (n) => n !== "frames" && !(job.type === "media.thumbnails" && n.endsWith("vtt")),
          );
          for (let offset = 0; offset < names.length; offset += 100) {
            const signed = await api(`${endpoint}/outputs/${rung.rung}/urls`, {
              ...lease,
              files: names.slice(offset, offset + 100),
            });
            for (let at = 0; at < signed.uploads.length; at += 8)
              await Promise.all(
                signed.uploads.slice(at, at + 8).map(async ({ name, url }) => {
                  const file = path.join(outputDir, name),
                    length = (await stat(file)).size;
                  const put = await fetch(url, {
                    method: "PUT",
                    headers: {
                      "Content-Type": name.endsWith("m3u8")
                        ? "application/vnd.apple.mpegurl"
                        : name.endsWith("jpg")
                          ? "image/jpeg"
                          : name.endsWith("vtt")
                            ? "text/vtt"
                            : "video/mp4",
                      "Content-Length": String(length),
                    },
                    body: createReadStream(file),
                    duplex: "half",
                    signal: controller.signal,
                  });
                  if (!put.ok) throw new Error(`HLS PUT HTTP ${put.status}`);
                }),
              );
          }
          await api(`${endpoint}/outputs/${rung.rung}/complete`, {
            ...lease,
            width: result.video.width,
            height: result.video.height,
            fps: source.fps,
            audio: !!source.audio,
            ...(job.type === "media.thumbnails"
              ? { sourceWidth: source.width, sourceHeight: source.height }
              : {}),
            ...(job.type === "media.review" || job.type === "media.thumbnails"
              ? { duration: Number(source.data.format.duration) }
              : {}),
          });
          console.log(
            JSON.stringify({
              jobId: job.jobId,
              rung: rung.rung,
              status: "ready",
              width: result.video.width,
              height: result.video.height,
              seconds: (Date.now() - start) / 1000,
            }),
          );
          await rm(outputDir, { recursive: true });
        }
        completed++;
      } catch (e) {
        failures++;
        console.error(
          JSON.stringify({
            jobId: job.jobId,
            status: "failed",
            error: String(heartbeatError || e),
          }),
        );
        await api(`${endpoint}/fail`, { ...lease, error: String(heartbeatError || e) }).catch((e) =>
          console.error(`Failure report: ${e.message}`),
        );
      } finally {
        activeController = undefined;
        clearInterval(timer);
        controller.abort();
        await rm(dir, { recursive: true, force: true });
      }
    }
    console.log(JSON.stringify({ completed, failures }));
    if (failures) process.exitCode = 1;
  }
} finally {
  await releaseLock();
}
