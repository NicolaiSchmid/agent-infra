"""Ship one Convex deployment's function logs to Vector (metrics.nix).

Long-polls the backend's /api/stream_function_logs on loopback, the
endpoint `npx convex logs` reads, and posts every entry as one JSON line to
Vector's local HTTP source, which ships it to the history host's
VictoriaLogs. The cursor moves on only after Vector accepted the batch, and
is kept in the state directory, so a restart resumes where it stopped. A
batch Vector refuses is retried on its own, never with the ones before it. The
very first start begins at the current head, like `npx convex logs`, not
with the backend's whole in-memory ring, and a backlog larger than
MAX_RESPONSE_BYTES is skipped with a message in the journal: either would
not fit this service's memory limit. Convex keeps these entries in memory only (MAX_UDF_EXECUTION
per backend), so an outage longer than that ring loses the oldest.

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
# Entries per request to Vector, so a catch-up after an outage never holds
# a second copy of the whole backlog.
SHIP_BATCH = 200
# A response larger than this (a backlog after a long outage) is not decoded:
# the poller skips to the head and says so, instead of running out of its
# memory limit (metrics.nix) and restarting at the same cursor forever.
# Measured on 2026-12-15: decoding 8 MiB of function log entries peaks at
# about 51 MiB resident, well inside the 128M limit.
MAX_RESPONSE_BYTES = 8 * 1024 * 1024


class BacklogTooLarge(Exception):
    pass


def read_key() -> str:
    path = os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "admin-key")
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def load_cursor(path: str) -> float | None:
    try:
        with open(path, encoding="utf-8") as f:
            return float(f.read().strip())
    except FileNotFoundError:
        return None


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
        raw = res.read(MAX_RESPONSE_BYTES + 1)
    if len(raw) > MAX_RESPONSE_BYTES:
        raise BacklogTooLarge
    body = json.loads(raw)
    del raw
    return body["entries"], float(body["newCursor"])


def post(vector: str, data: bytes) -> None:
    req = urllib.request.Request(vector, data=data, method="POST", headers={"Content-Type": "application/x-ndjson"})
    with urllib.request.urlopen(req, timeout=30) as res:
        res.read()


def ship(vector: str, deployment: str, entries: list) -> None:
    """Every batch until Vector takes it, so an accepted batch is never sent again."""
    for start in range(0, len(entries), SHIP_BATCH):
        lines = []
        for entry in entries[start:start + SHIP_BATCH]:
            entry["deployment"] = deployment
            # Vector's HTTP source sets its own `timestamp`; the entry's own
            # time travels under this name and becomes the log's time there.
            entry["convexTimestamp"] = entry.pop("timestamp", None)
            lines.append(json.dumps(entry, separators=(",", ":")))
        data = ("\n".join(lines) + "\n").encode()
        del lines
        backoff = 1
        while True:
            try:
                post(vector, data)
                break
            except (urllib.error.URLError, OSError) as error:
                print(f"{deployment}: Vector refused a batch ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
                time.sleep(backoff)
                backoff = min(backoff * 2, BACKOFF_MAX_S)


def failure(error: Exception) -> str:
    # The reason only: no URL query and no header is ever printed.
    return str(getattr(error, "code", None) or type(error).__name__)


def step(backend: str, key: str, vector: str, deployment: str, state: str, cursor: float) -> float:
    """One poll and its delivery; returns the cursor now on disk."""
    entries, new_cursor = poll(backend, key, cursor)
    if entries:
        ship(vector, deployment, entries)
    if new_cursor != cursor:
        # Moved on only once it is on disk.
        save_cursor(state, new_cursor)
    return new_cursor


def main() -> None:
    deployment, backend, vector = sys.argv[1:4]
    state = os.path.join(os.environ["STATE_DIRECTORY"], "cursor")
    key = read_key()
    cursor = load_cursor(state)
    if cursor is None:
        # First start: the head, in the backend's milliseconds.
        cursor = time.time() * 1000
        save_cursor(state, cursor)
    backoff = 1
    while True:
        try:
            cursor = step(backend, key, vector, deployment, state, cursor)
            backoff = 1
        except BacklogTooLarge:
            head = time.time() * 1000
            print(
                f"{deployment}: backlog since cursor {cursor!r} exceeds {MAX_RESPONSE_BYTES} bytes; "
                f"skipping to the head, these function logs are not shipped",
                file=sys.stderr,
                flush=True,
            )
            save_cursor(state, head)
            cursor = head
        except (urllib.error.URLError, OSError, ValueError, KeyError) as error:
            print(f"{deployment}: poll failed ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
            time.sleep(backoff)
            backoff = min(backoff * 2, BACKOFF_MAX_S)


if __name__ == "__main__":
    main()
