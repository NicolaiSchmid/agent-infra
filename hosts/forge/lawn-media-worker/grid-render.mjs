import path from "node:path";
import { mkdir, writeFile, stat } from "node:fs/promises";
import {
  renditionLayout,
  THUMBNAIL_JPEG_QUALITY,
  STORYBOARD_JPEG_QUALITY,
  STORYBOARD_BACKGROUND,
} from "../convex/mediaThumbnails.ts";
import { run } from "./proxy-encode.mjs";
const q = (quality) => String(Math.max(2, Math.min(31, Math.round(2 + (1 - quality) * 18))));
const scale = (w, h) =>
  `scale=${w}:${h}:flags=lanczos:out_color_matrix=bt601:out_range=pc,format=yuvj420p`;
async function frame(input, time, width, height, output, quality, signal, streamIndex) {
  await run(
    process.env.FFMPEG || "ffmpeg",
    [
      "-hide_banner",
      "-nostdin",
      "-y",
      "-ss",
      time.toFixed(5),
      "-i",
      input,
      "-map",
      `0:${streamIndex}`,
      "-an",
      "-frames:v",
      "1",
      "-vf",
      scale(width, height),
      "-q:v",
      q(quality),
      output,
    ],
    { signal },
  );
}
const timestamp = (seconds) => {
  const ms = Math.round(seconds * 1000);
  return `${String(Math.floor(ms / 3600000)).padStart(2, "0")}:${String(Math.floor(ms / 60000) % 60).padStart(2, "0")}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}.${String(ms % 1000).padStart(3, "0")}`;
};
// Import the canonical pure layout directly: Node 24 strips its TypeScript types.
export async function renderGrid(source, input, outputDir, kind, signal) {
  const duration = Number(source.data.format.duration);
  if (!Number.isFinite(duration) || duration <= 0) throw new Error("Source duration unavailable");
  const layout = renditionLayout(source.width, source.height, duration);
  if (kind === "poster") {
    await frame(
      input,
      layout.still.time,
      layout.still.width,
      layout.still.height,
      path.join(outputDir, "poster.jpg"),
      THUMBNAIL_JPEG_QUALITY,
      signal,
      source.video.index,
    );
    return { width: layout.still.width, height: layout.still.height, duration, layout };
  }
  const board = layout.storyboard;
  if (!board) throw new Error("Storyboard layout unavailable");
  const frames = path.join(outputDir, "frames");
  await mkdir(frames);
  for (let i = 0; i < board.frameCount; i++)
    await frame(
      input,
      board.times[i],
      board.frameWidth,
      board.frameHeight,
      path.join(frames, `${String(i).padStart(3, "0")}.jpg`),
      1,
      signal,
      source.video.index,
    );
  for (let quality = STORYBOARD_JPEG_QUALITY; quality >= 0.3; quality -= 0.1) {
    await run(
      process.env.FFMPEG || "ffmpeg",
      [
        "-hide_banner",
        "-nostdin",
        "-y",
        "-framerate",
        "1",
        "-i",
        path.join(frames, "%03d.jpg"),
        "-vf",
        `tile=${board.columns}x${board.rows}:color=0x${STORYBOARD_BACKGROUND.slice(1)},format=yuvj420p`,
        "-frames:v",
        "1",
        "-q:v",
        q(quality),
        path.join(outputDir, "sprite.jpg"),
      ],
      { signal },
    );
    if ((await stat(path.join(outputDir, "sprite.jpg"))).size <= 900000) break;
  }
  if ((await stat(path.join(outputDir, "sprite.jpg"))).size > 900000)
    throw new Error("Storyboard is too large");
  const cues = Array.from(
    { length: board.frameCount },
    (_, i) =>
      `${timestamp((i * duration) / board.frameCount)} --> ${timestamp(((i + 1) * duration) / board.frameCount)}\nsprite.jpg#xywh=${(i % board.columns) * board.frameWidth},${Math.floor(i / board.columns) * board.frameHeight},${board.frameWidth},${board.frameHeight}\n`,
  );
  await writeFile(path.join(outputDir, "thumbnails.vtt"), `WEBVTT\n\n${cues.join("\n")}`);
  return {
    width: board.frameWidth * board.columns,
    height: board.frameHeight * board.rows,
    duration,
    layout,
  };
}
