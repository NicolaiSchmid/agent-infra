"""Ship one Convex deployment's function logs to Vector (metrics.nix).

Long-polls the backend's /api/stream_function_logs on loopback, the
endpoint `npx convex logs` reads, and posts every entry as one JSON line to
Vector's local HTTP source, which ships it to the history host's
VictoriaLogs. The cursor moves on only after Vector accepted the batch, and
is kept in the state directory, so a restart resumes where it stopped.
Convex keeps these entries in memory only (MAX_UDF_EXECUTION per backend),
so an outage longer than that ring loses the oldest.

The admin key comes from systemd's credential directory (LoadCredential) and
is only ever sent to the backend on 127.0.0.1. It is never logged.

Usage: convex-function-logs <deployment> <backend url> <vector url>
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

# The client version June's Convex CLI pins; the backend answers structured
# log lines to CLI clients.
CLIENT = "npm-cli-1.32.0"
# The backend answers within 60 s when nothing happens.
POLL_TIMEOUT_S = 90
BACKOFF_MAX_S = 60


def read_key() -> str:
    path = os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "admin-key")
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def load_cursor(path: str) -> float:
    try:
        with open(path, encoding="utf-8") as f:
            return float(f.read().strip() or 0)
    except FileNotFoundError:
        return 0.0


def save_cursor(path: str, cursor: float) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(repr(cursor))
    os.replace(tmp, path)


def poll(backend: str, key: str, cursor: float) -> tuple[list, float]:
    req = urllib.request.Request(
        f"{backend}/api/stream_function_logs?cursor={cursor!r}",
        headers={"Authorization": f"Convex {key}", "Convex-Client": CLIENT},
    )
    with urllib.request.urlopen(req, timeout=POLL_TIMEOUT_S) as res:
        body = json.load(res)
    return body["entries"], float(body["newCursor"])


def ship(vector: str, deployment: str, entries: list) -> None:
    lines = []
    for entry in entries:
        entry["deployment"] = deployment
        # Vector's HTTP source sets its own `timestamp`; the entry's own time
        # travels under this name and becomes the log's time there.
        entry["convexTimestamp"] = entry.pop("timestamp", None)
        lines.append(json.dumps(entry, separators=(",", ":")))
    data = ("\n".join(lines) + "\n").encode()
    req = urllib.request.Request(vector, data=data, method="POST", headers={"Content-Type": "application/x-ndjson"})
    with urllib.request.urlopen(req, timeout=30) as res:
        res.read()


def main() -> None:
    deployment, backend, vector = sys.argv[1:4]
    state = os.path.join(os.environ["STATE_DIRECTORY"], "cursor")
    key = read_key()
    cursor = load_cursor(state)
    backoff = 1
    while True:
        try:
            entries, new_cursor = poll(backend, key, cursor)
            if entries:
                ship(vector, deployment, entries)
            if new_cursor != cursor:
                cursor = new_cursor
                save_cursor(state, cursor)
            backoff = 1
        except (urllib.error.URLError, OSError, ValueError, KeyError) as error:
            # The reason only: an HTTPError's URL holds no secret, but its
            # headers are never printed.
            reason = getattr(error, "code", None) or type(error).__name__
            print(f"{deployment}: poll or ship failed ({reason}), retrying in {backoff} s", file=sys.stderr, flush=True)
            time.sleep(backoff)
            backoff = min(backoff * 2, BACKOFF_MAX_S)


if __name__ == "__main__":
    main()
