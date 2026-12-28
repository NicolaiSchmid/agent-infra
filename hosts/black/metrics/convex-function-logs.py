"""Ship one Convex deployment's function logs to Vector (metrics.nix).

Long-polls the backend's /api/stream_function_logs on loopback, the
endpoint `npx convex logs` reads, and posts every entry as one JSON line to
Vector's local HTTP source, which ships it to the history host's
VictoriaLogs. The cursor moves on only after Vector accepted the batch, and
is kept in the state directory with the last entry of the current poll
Vector acknowledged, so a refused batch or a restart does not resend what
was acknowledged. Delivery is at least once: a batch Vector took whose
acknowledgement was lost (a timeout, a restart in between) is sent again.
Queries count distinct executionHash values (runbooks/observability.md). The
very first start begins at the current head, like `npx convex logs`, not
with the backend's whole in-memory ring, and a backlog larger than
MAX_RESPONSE_BYTES is skipped with a message in the journal: either would
not fit this service's memory limit. Convex keeps these entries in memory only (MAX_UDF_EXECUTION
per backend), so an outage longer than that ring loses the oldest.

The key is a read-only admin key (convex/read-only-key.py, minted by
history-shipping.nix): enough for the log stream, refused for any write. It
is the copy history-shipping.nix checked and put in this service's runtime
directory before the start, and is only ever sent to the backend on
127.0.0.1. It is never logged.

Usage: convex-function-logs <deployment> <backend url> <vector url>
"""

import hashlib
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
BATCH_BYTES = 1024 * 1024
# A response larger than this (a backlog after a long outage) is not decoded:
# the poller skips to the head and says so, instead of running out of its
# memory limit (metrics.nix) and restarting at the same cursor forever.
# Measured on 2026-12-15: decoding 8 MiB of function log entries peaks at
# about 51 MiB resident, well inside the 128M limit.
MAX_RESPONSE_BYTES = 8 * 1024 * 1024


class BacklogTooLarge(Exception):
    pass


def read_key() -> str:
    path = os.path.join(os.environ["RUNTIME_DIRECTORY"], "admin-key")
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def load_state(path: str) -> tuple[float, str] | None:
    """The cursor, and the last entry of the poll from it that Vector has."""
    try:
        with open(path, encoding="utf-8") as f:
            fields = f.read().split()
    except FileNotFoundError:
        return None
    return float(fields[0]), fields[1] if len(fields) > 1 else ""


def save_state(path: str, cursor: float, last: str = "") -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"{cursor!r} {last}")
    os.replace(tmp, path)


def count_file(path: str) -> int:
    try:
        with open(path, encoding="utf-8") as f:
            return int(f.read().strip() or 0)
    except (FileNotFoundError, ValueError):
        return 0


def write_count(path: str, count: int) -> None:
    if count_file(path) != count:
        with open(path, "w", encoding="utf-8") as f:
            f.write(str(count))


def legacy_identity(entry: dict) -> str:
    """One entry, as stable as Convex makes it: kind, execution and time."""
    return f"{entry.get('kind')}|{entry.get('executionId')}|{entry.get('timestamp')!r}".replace(" ", "_")


def identity(entry: dict) -> str:
    return hashlib.sha256(legacy_identity(entry).encode()).hexdigest()


def unshipped(entries: list, last: str) -> list:
    """The entries after the one Vector last took. If that one is gone (the
    backend restarted or its ring moved on), all of them: a duplicate is
    better than a gap."""
    if last:
        for i, entry in enumerate(entries):
            if last in (identity(entry), legacy_identity(entry)):
                return entries[i + 1:]
    return entries


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """The admin key goes to the backend on loopback and nowhere else: a
    redirect is an error, never followed with the key."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, "redirect refused", headers, fp)


BACKEND = urllib.request.build_opener(NoRedirect)


def poll(backend: str, key: str, cursor: float) -> tuple[list, float]:
    req = urllib.request.Request(
        f"{backend}/api/stream_function_logs?cursor={cursor!r}",
        headers={"Authorization": f"Convex {key}", "Convex-Client": CLIENT},
    )
    with BACKEND.open(req, timeout=POLL_TIMEOUT_S) as res:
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


def batches(deployment: str, entries: list):
    """Encoded batches of at most SHIP_BATCH entries and BATCH_BYTES, with
    the identity of each batch's last entry. An entry larger than BATCH_BYTES
    goes alone, whole: it is at most MAX_RESPONSE_BYTES, which bounds memory
    (BATCH_BYTES only keeps requests to Vector small in the common case)."""
    lines: list[bytes] = []
    size = 0
    tail = ""
    for entry in entries:
        key = identity(entry)
        # Rebuild before posting, including on retries. Convex errors,
        # arguments, identifiers (HTTP paths) and console output may be content.
        event = {
            "deployment": deployment,
            "failed": entry.get("error") is not None,
        }
        for field in ("timestamp", "executionTime"):
            if type(entry.get(field)) in (int, float):
                event["convexTimestamp" if field == "timestamp" else field] = entry[field]
        if entry.get("kind") in ("Completion", "Progress"):
            event["kind"] = entry["kind"]
        if entry.get("udfType") in ("Query", "Mutation", "Action", "HttpAction"):
            event["udfType"] = entry["udfType"]
        execution = entry.get("executionId")
        if isinstance(execution, str):
            event["executionHash"] = hashlib.sha256(execution.encode()).hexdigest()
        line = json.dumps(event, separators=(",", ":"), ensure_ascii=False).encode() + b"\n"
        if lines and (len(lines) >= SHIP_BATCH or size + len(line) > BATCH_BYTES):
            yield b"".join(lines), len(lines), tail
            lines, size = [], 0
        lines.append(line)
        size += len(line)
        tail = key
    if lines:
        yield b"".join(lines), len(lines), tail


def deliver(vector: str, deployment: str, lines: list) -> None:
    """Post lines until Vector acknowledges them. A batch Vector rejects as
    a bad or too large payload (400, 413) is split in halves and each half
    sent again, so only the entry at fault is skipped, said so, and the
    logs after it keep flowing. Any other refusal (a wrong path, auth, a
    timeout) is about the endpoint, not the entries: retry."""
    backoff = 1
    while True:
        try:
            post(vector, b"".join(lines))
            return
        except urllib.error.HTTPError as error:
            if error.code in (400, 413):
                if len(lines) > 1:
                    half = len(lines) // 2
                    deliver(vector, deployment, lines[:half])
                    deliver(vector, deployment, lines[half:])
                else:
                    print(f"{deployment}: Vector rejected an entry ({error.code}); it is not shipped", file=sys.stderr, flush=True)
                return
            print(f"{deployment}: Vector refused a batch ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
        except (urllib.error.URLError, OSError) as error:
            print(f"{deployment}: Vector refused a batch ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
        time.sleep(backoff)
        backoff = min(backoff * 2, BACKOFF_MAX_S)


def ship(vector: str, deployment: str, entries: list, state: str, cursor: float) -> None:
    """Every batch until Vector acknowledges it, recording the last entry
    after each, so an acknowledged batch is not sent again."""
    for data, _count, last in batches(deployment, entries):
        deliver(vector, deployment, [line + b"\n" for line in data.split(b"\n") if line])
        save_state(state, cursor, last)


def failure(error: Exception) -> str:
    # The reason only: no URL query and no header is ever printed.
    return str(getattr(error, "code", None) or type(error).__name__)


def step(backend: str, key: str, vector: str, deployment: str, state: str, cursor: float, last: str) -> float:
    """One poll and its delivery; returns the cursor now on disk."""
    entries, new_cursor = poll(backend, key, cursor)
    pending = unshipped(entries, last)
    del entries
    if pending:
        ship(vector, deployment, pending, state, cursor)
    if new_cursor != cursor:
        save_state(state, new_cursor)
    return new_cursor


def main() -> None:
    deployment, backend, vector = sys.argv[1:4]
    state = os.path.join(os.environ["STATE_DIRECTORY"], "cursor")
    key = read_key()
    saved = load_state(state)
    if saved is None:
        # First start: the head, in the backend's milliseconds.
        saved = (time.time() * 1000, "")
        save_state(state, saved[0])
    # Kills by the memory limit, counted by systemd's ExecStopPost
    # (history-shipping.nix): after three in a row the backlog at this
    # cursor is skipped; a poll that completes clears the count.
    ooms = os.path.join(os.environ["STATE_DIRECTORY"], "oom-kills")
    backoff = 1
    while True:
        # The checkpoint on disk is the truth: after any failure the next
        # poll starts from what was saved last.
        cursor, last = load_state(state) or saved
        try:
            if count_file(ooms) >= 3:
                raise BacklogTooLarge
            step(backend, key, vector, deployment, state, cursor, last)
            write_count(ooms, 0)
            backoff = 1
        except BacklogTooLarge:
            head = time.time() * 1000
            print(
                f"{deployment}: backlog since cursor {cursor!r} exceeds {MAX_RESPONSE_BYTES} bytes or killed this poller three times; "
                f"skipping to the head, these function logs are not shipped",
                file=sys.stderr,
                flush=True,
            )
            save_state(state, head)
            write_count(ooms, 0)
        except urllib.error.HTTPError as error:
            if error.code in (401, 403):
                # A rotated key: exit, and systemd restarts the poller with
                # the key as checked again (history-shipping.nix).
                print(f"{deployment}: backend refused the key ({error.code}); restarting to reload it", file=sys.stderr, flush=True)
                sys.exit(1)
            print(f"{deployment}: poll failed ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
            time.sleep(backoff)
            backoff = min(backoff * 2, BACKOFF_MAX_S)
        except (urllib.error.URLError, OSError, ValueError, KeyError) as error:
            print(f"{deployment}: poll failed ({failure(error)}), retrying in {backoff} s", file=sys.stderr, flush=True)
            time.sleep(backoff)
            backoff = min(backoff * 2, BACKOFF_MAX_S)


if __name__ == "__main__":
    main()
