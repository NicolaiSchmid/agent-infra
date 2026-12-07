// Small grid renditions of library media: a still thumbnail per version and, for
// video, a storyboard sprite for instant hover scrubbing. Both are generated in
// the browser (at upload time from the local file, otherwise lazily by the first
// team member who sees the tile) and stored as ordinary bundle files. Pixels are
// the source's own (a Log clip stays Log); display conversion happens client-side
// from the source file's colour metadata, so a later metadata fix needs no rerender.
//
// Pure code shared by Convex queries and the browser.

export const THUMBNAIL_ROLE = "thumbnail";
export const STORYBOARD_ROLE = "storyboard";
export const THUMBNAIL_NAMESPACE = "lawn.thumbnail";
export const STORYBOARD_NAMESPACE = "lawn.storyboard";
export const THUMBNAIL_SCHEMA_VERSION = 1;

/** Roles of generated grid renditions: derivatives, never bundle content a user edits. */
export const RENDITION_ROLES: readonly string[] = [THUMBNAIL_ROLE, STORYBOARD_ROLE];
export function isRenditionRole(role: string) {
  return RENDITION_ROLES.includes(role);
}

/**
 * A rendition upload with no activity for this long is abandoned: it no longer blocks
 * another client (or the server backfill) from generating that rendition.
 */
export const RENDITION_RESERVATION_TTL_MS = 10 * 60_000;

type RenditionRow = {
  role: string;
  status: string;
  uploadUpdatedAt?: number;
  _creationTime: number;
};

/** An available rendition, or one a client is uploading right now. */
export function isLiveRendition(file: RenditionRow, now: number) {
  if (!isRenditionRole(file.role)) return false;
  if (file.status === "available") return true;
  return (
    file.status === "pending" &&
    now - (file.uploadUpdatedAt ?? file._creationTime) < RENDITION_RESERVATION_TTL_MS
  );
}

/** Long edge of a stored thumbnail: sharp on a ~240px tile at 2x, ~20–40 KB as JPEG. */
export const THUMBNAIL_MAX_EDGE = 480;
/**
 * Long edge of one storyboard frame. Small on purpose: the sheet carries many frames, and
 * the hover video takes over with full-resolution frames once it has loaded.
 */
export const STORYBOARD_FRAME_EDGE = 192;
/** Frames per second of clip, so scrubbing a short drone clip stays fluid. */
export const STORYBOARD_FRAMES_PER_SECOND = 4;
export const STORYBOARD_MIN_FRAMES = 24;
export const STORYBOARD_MAX_FRAMES = 60;
export const STORYBOARD_COLUMNS = 8;

export type ThumbnailInfo = {
  /** The file whose pixels the thumbnail shows (its colour metadata applies). */
  sourceFileId: string;
  /** Source dimensions, i.e. the native aspect ratio. */
  width: number;
  height: number;
  durationSeconds?: number;
};

export type StoryboardInfo = {
  sourceFileId: string;
  frameCount: number;
  columns: number;
  frameWidth: number;
  frameHeight: number;
  durationSeconds: number;
};

type Envelope = { namespace: string; json: string } | undefined | null;

const positive = (value: unknown): value is number =>
  typeof value === "number" && Number.isFinite(value) && value > 0;

function parse(envelope: Envelope, namespace: string): Record<string, unknown> | null {
  if (!envelope || envelope.namespace !== namespace) return null;
  try {
    const value: unknown = JSON.parse(envelope.json);
    return value && typeof value === "object" && !Array.isArray(value)
      ? (value as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

export function parseThumbnailInfo(envelope: Envelope): ThumbnailInfo | null {
  const value = parse(envelope, THUMBNAIL_NAMESPACE);
  if (!value || typeof value.sourceFileId !== "string") return null;
  if (!positive(value.width) || !positive(value.height)) return null;
  return {
    sourceFileId: value.sourceFileId,
    width: value.width,
    height: value.height,
    durationSeconds: positive(value.durationSeconds) ? value.durationSeconds : undefined,
  };
}

export function parseStoryboardInfo(envelope: Envelope): StoryboardInfo | null {
  const value = parse(envelope, STORYBOARD_NAMESPACE);
  if (!value || typeof value.sourceFileId !== "string") return null;
  const { frameCount, columns, frameWidth, frameHeight, durationSeconds } = value;
  if (
    !Number.isInteger(frameCount) ||
    !Number.isInteger(columns) ||
    !positive(frameCount) ||
    !positive(columns) ||
    frameCount > 200 ||
    !positive(frameWidth) ||
    !positive(frameHeight) ||
    !positive(durationSeconds)
  )
    return null;
  return {
    sourceFileId: value.sourceFileId,
    frameCount,
    columns,
    frameWidth,
    frameHeight,
    durationSeconds,
  };
}

/**
 * STORYBOARD_FRAMES_PER_SECOND, at least STORYBOARD_MIN_FRAMES and at most
 * STORYBOARD_MAX_FRAMES: an 8 s clip gets 32 frames, anything over 15 s gets 60.
 */
export function storyboardFrameCount(durationSeconds: number) {
  if (!positive(durationSeconds)) return 0;
  return Math.max(
    STORYBOARD_MIN_FRAMES,
    Math.min(STORYBOARD_MAX_FRAMES, Math.round(durationSeconds * STORYBOARD_FRAMES_PER_SECOND)),
  );
}

/** A storyboard made under an older, sparser layout; the admin backfill re-renders it. */
export function isSparseStoryboard(info: StoryboardInfo | null) {
  return !!info && info.frameCount < storyboardFrameCount(info.durationSeconds);
}

/** Frame i shows the middle of its slice of the clip. */
export function storyboardTimes(durationSeconds: number, frameCount: number) {
  return Array.from({ length: frameCount }, (_, i) => ((i + 0.5) / frameCount) * durationSeconds);
}

/** Pointer position (0–1 across the tile) to the storyboard frame shown there. */
export function storyboardFrameAt(fraction: number, frameCount: number) {
  if (frameCount <= 0) return 0;
  const clamped = Math.min(Math.max(fraction, 0), 1);
  return Math.min(frameCount - 1, Math.floor(clamped * frameCount));
}

/** Skips the often black first frames without landing deep in a short clip. */
export function posterTime(durationSeconds: number) {
  if (!positive(durationSeconds)) return 0;
  return Math.min(1, durationSeconds / 4);
}

/** Scales (width, height) so the long edge is at most `maxEdge`; never upscales. */
export function fitWithin(width: number, height: number, maxEdge: number) {
  const scale = Math.min(1, maxEdge / Math.max(width, height));
  return {
    width: Math.max(1, Math.round(width * scale)),
    height: Math.max(1, Math.round(height * scale)),
  };
}

/** JPEG quality (0–1) of stored stills and storyboard sheets. */
export const THUMBNAIL_JPEG_QUALITY = 0.78;
export const STORYBOARD_JPEG_QUALITY = 0.7;
/** Fill behind storyboard frames (a partial last row). */
export const STORYBOARD_BACKGROUND = "#1a1a1a";

/**
 * Everything about the renditions of one source that both the browser capture and the
 * server backfill (scripts/backfill-grid-renditions.mjs) must agree on: the still's size
 * and time, and the storyboard's frame size, grid and frame times. `width`/`height` are
 * the source's display dimensions.
 */
export function renditionLayout(width: number, height: number, durationSeconds: number) {
  const still = fitWithin(width, height, THUMBNAIL_MAX_EDGE);
  const frameCount = storyboardFrameCount(durationSeconds);
  const frame = fitWithin(width, height, STORYBOARD_FRAME_EDGE);
  const columns = Math.min(STORYBOARD_COLUMNS, frameCount);
  return {
    still: { ...still, time: posterTime(durationSeconds) },
    storyboard: frameCount
      ? {
          frameCount,
          columns,
          rows: Math.ceil(frameCount / columns),
          frameWidth: frame.width,
          frameHeight: frame.height,
          times: storyboardTimes(durationSeconds, frameCount),
        }
      : null,
  };
}
