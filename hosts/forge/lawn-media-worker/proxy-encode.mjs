import { spawn } from "node:child_process";
export const LADDER = [
  {
    rung: "240p",
    height: 240,
    bitrate: "250k",
    maxrate: "400k",
    bufsize: "800k",
    bandwidth: 528000,
  },
  {
    rung: "360p",
    height: 360,
    bitrate: "800k",
    maxrate: "1200k",
    bufsize: "2400k",
    bandwidth: 1328000,
  },
  {
    rung: "720p",
    height: 720,
    bitrate: "2500k",
    maxrate: "3500k",
    bufsize: "7000k",
    bandwidth: 3628000,
  },
  { rung: "1080p", height: 1080, bitrate: "6M", maxrate: "8M", bufsize: "12M", bandwidth: 8128000 },
];
export function run(command, args, { signal } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { signal, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "",
      stderr = "";
    child.stdout.on("data", (c) => (stdout = (stdout + c).slice(-200000)));
    child.stderr.on("data", (c) => (stderr = (stderr + c).slice(-4000)));
    child.on("error", reject);
    child.on("close", (code) =>
      code === 0 ? resolve(stdout) : reject(new Error(`${command} exited ${code}: ${stderr}`)),
    );
  });
}
export async function probe(file, ffprobe = process.env.FFPROBE || "ffprobe", signal) {
  const data = JSON.parse(
    await run(ffprobe, ["-v", "error", "-show_streams", "-show_format", "-of", "json", file], {
      signal,
    }),
  );
  const video = data.streams.find((s) => s.codec_type === "video" && !s.disposition?.attached_pic);
  if (!video) throw new Error("Source has no main video stream");
  const rotation = Number(
    video.side_data_list?.find((s) => s.rotation !== undefined)?.rotation ||
      video.tags?.rotate ||
      0,
  );
  const sar = (video.sample_aspect_ratio || "1:1").split(":").map(Number);
  let width = video.width * (sar[0] > 0 && sar[1] > 0 ? sar[0] / sar[1] : 1),
    height = video.height;
  if (Math.abs(rotation) % 180 === 90) [width, height] = [height, width];
  const [n, d] = (video.avg_frame_rate || video.r_frame_rate || "30/1").split("/").map(Number);
  const fps = Number.isFinite(n / d) && n / d > 0 ? Math.min(60, n / d) : 30;
  return {
    data,
    video,
    width,
    height,
    fps,
    audio: data.streams.find((s) => s.codec_type === "audio"),
  };
}
export function dimensions(source, shortEdge) {
  const scale = Math.min(1, shortEdge / Math.min(source.width, source.height));
  return {
    width: Math.max(2, Math.floor((source.width * scale) / 2) * 2),
    height: Math.max(2, Math.floor((source.height * scale) / 2) * 2),
  };
}
export function encodeArgs(source, rung, input, output, encoder = "software") {
  const { width, height } = dimensions(source, rung.height),
    hardware = encoder === "videotoolbox",
    fps = source.fps || 30,
    gop = Math.round(fps * 2);
  const args = ["-hide_banner", "-nostdin", "-y"];
  if (hardware) args.push("-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld");
  args.push("-i", input, "-map", `0:${source.video.index}`);
  if (source.audio)
    args.push("-map", `0:${source.audio.index}`, "-c:a", "aac", "-b:a", rung.audioBitrate || "96k");
  else args.push("-an");
  args.push("-map_metadata", "-1", "-map_chapters", "-1", "-sn", "-dn");
  if (hardware) args.push("-vf", `scale_vt=w=${width}:h=${height}`, "-c:v", "h264_videotoolbox");
  else
    args.push(
      "-vf",
      `scale=${width}:${height},setsar=1,format=yuv420p`,
      "-c:v",
      "libx264",
      "-preset",
      "veryfast",
      "-threads",
      process.env.PROXY_THREADS || "4",
      "-sc_threshold",
      "0",
      "-keyint_min",
      String(gop),
    );
  args.push(
    "-profile:v",
    "high",
    "-b:v",
    rung.bitrate,
    "-maxrate",
    rung.maxrate,
    "-bufsize",
    rung.bufsize,
    "-r",
    String(fps),
    "-g",
    String(gop),
    "-force_key_frames",
    "expr:gte(t,n_forced*2)",
  );
  for (const [field, flag] of [
    ["color_primaries", "-color_primaries"],
    ["color_transfer", "-color_trc"],
    ["color_space", "-colorspace"],
    ["color_range", "-color_range"],
  ])
    if (source.video[field] && source.video[field] !== "unknown")
      args.push(flag, source.video[field]);
  args.push(
    "-f",
    "hls",
    "-hls_time",
    "2",
    "-hls_playlist_type",
    "vod",
    "-hls_segment_type",
    "fmp4",
    "-hls_fmp4_init_filename",
    "init.mp4",
    "-hls_flags",
    "independent_segments",
    "-hls_segment_filename",
    output.replace(/index\.m3u8$/, "seg-%06d.m4s"),
    output,
  );
  return args;
}
export async function encode(
  source,
  rung,
  input,
  output,
  {
    encoder = "software",
    ffmpeg = process.env.FFMPEG || "ffmpeg",
    ffprobe = process.env.FFPROBE || "ffprobe",
    signal,
  } = {},
) {
  await run(ffmpeg, encodeArgs(source, rung, input, output, encoder), { signal });
  const result = await probe(output, ffprobe, signal);
  if (
    result.video.codec_name !== "h264" ||
    result.video.pix_fmt !== "yuv420p" ||
    result.video.profile !== "High" ||
    result.data.streams.some((s) => !["video", "audio"].includes(s.codec_type))
  )
    throw new Error("Encoded HLS violates H.264 High/8-bit/main streams contract");
  return result;
}
