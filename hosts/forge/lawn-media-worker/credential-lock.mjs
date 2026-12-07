// A PID alone survives container restarts as PID 1. Include the process's birth identity.
import { readFile, writeFile, link, rm, stat } from "node:fs/promises";
import { hostname } from "node:os";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { randomUUID } from "node:crypto";
const exec = promisify(execFile);
async function identity(pid) {
  try {
    if (process.platform === "linux") {
      const [boot, proc] = await Promise.all([
        readFile("/proc/sys/kernel/random/boot_id", "utf8"),
        readFile(`/proc/${pid}/stat`, "utf8"),
      ]);
      // comm may contain spaces and parentheses; field 22 follows the closing ')'.
      return `${boot.trim()}:${proc.slice(proc.lastIndexOf(")") + 2).split(" ")[19]}`;
    }
    const { stdout } = await exec("/bin/ps", ["-p", String(pid), "-o", "lstart="]);
    return stdout.trim() || null;
  } catch (error) {
    if (error.code === "ENOENT" || error.code === "ESRCH" || error.code === 1) return null;
    throw error;
  }
}
function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    if (error.code === "ESRCH") return false;
    throw error;
  }
}
export async function acquireCredentialLock(filename) {
  const owner = {
    pid: process.pid,
    host: hostname(),
    start: await identity(process.pid),
    nonce: randomUUID(),
  };
  if (!owner.start) throw new Error("Could not identify worker process");
  const temp = `${filename}.${owner.nonce}.tmp`;
  // Publish a complete record atomically: a crash cannot leave an empty lock.
  await writeFile(temp, JSON.stringify(owner), { mode: 0o600, flag: "wx" });
  try {
    for (let attempt = 0; attempt < 8; attempt++) {
      try {
        await link(temp, filename);
        return async () => {
          const saved = JSON.parse(await readFile(filename, "utf8").catch(() => "null"));
          if (saved?.nonce === owner.nonce) await rm(filename, { force: true });
        };
      } catch (error) {
        if (error.code !== "EEXIST") throw error;
      }
      let previous, info;
      try {
        info = await stat(filename);
        previous = JSON.parse(await readFile(filename, "utf8"));
      } catch (error) {
        if (error.code === "ENOENT") continue;
        throw new Error("Invalid credential lock; inspect it before removing", { cause: error });
      }
      // Migrate old numeric locks. Our own PID cannot represent an older live worker.
      const live =
        typeof previous === "number"
          ? previous !== process.pid && alive(previous)
          : previous?.host === owner.host &&
            previous?.start &&
            previous.start === (await identity(previous.pid));
      if (live) throw new Error(`Credential file is in use by process ${previous.pid ?? previous}`);
      // Do not unlink a replacement installed while this stale record was inspected.
      const current = await stat(filename).catch((error) => {
        if (error.code === "ENOENT") return null;
        throw error;
      });
      if (current?.ino === info.ino && current.dev === info.dev)
        await rm(filename, { force: true });
    }
    throw new Error("Could not acquire credential lock");
  } finally {
    await rm(temp, { force: true });
  }
}
