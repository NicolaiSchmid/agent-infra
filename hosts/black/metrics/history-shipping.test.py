"""Run black's Vector transforms and Elasticsearch sinks against loopback."""
import gzip
import json
import re
import runpy
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import Mock, patch

import yaml

HERE = Path(__file__).resolve().parent
poller = runpy.run_path(str(HERE / "convex-function-logs.py"))
secret = "synthetic-private-marker"
received = {"9428": [], "9430": []}


class Bulk(BaseHTTPRequestHandler):
    def do_POST(self):
        port = self.path.split("/")[1]
        assert self.path.startswith(f"/{port}/insert/elasticsearch/_bulk?")
        data = gzip.decompress(self.rfile.read(int(self.headers["Content-Length"])))
        assert secret.encode() not in data, data
        received[port].extend(json.loads(row) for row in data.splitlines()[1::2])
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"errors":false,"items":[]}')

    def log_message(self, *args):
        pass


def check_local_copies_and_monitoring():
    assert "MaxRetentionSec=180day" in (HERE.parents[2] / "modules/log-retention.nix").read_text()
    for service in yaml.safe_load((HERE / "compose.yaml").read_text())["services"].values():
        assert service["logging"]["driver"] == "journald"
    config = yaml.safe_load((HERE / "otelcol-hostnet.yaml").read_text())
    jobs = config["receivers"]["prometheus/history"]["config"]["scrape_configs"]
    jobs = {job["job_name"]: job for job in jobs}
    rule, = jobs["history"]["metric_relabel_configs"]
    assert rule["action"] == "keep"
    for job in ("backup", "expire"):
        assert re.fullmatch(rule["regex"], f"history_operational_{job}_last_success_timestamp_seconds")
    assert not re.fullmatch(rule["regex"], "history_operational_private")
    assert jobs["history-logs"]["static_configs"] == [
        {"targets": [f"history.takaya-buri.ts.net:{port}"],
         "labels": {"deployment": "history", "store": name}}
        for name, port in zip(("security", "operational"), received)
    ]


def run(tmp, server):
    settings = json.loads(subprocess.check_output([
        "nix", "eval", "--impure", "--json", "--expr",
        '((import ./hosts/black/history-shipping.nix {stateDir="/test";}) '
        '{config={};lib={};pkgs={};}).services.vector.settings',
    ]))
    settings["data_dir"] = str(tmp)
    csv = tmp / "containers.csv"
    csv.write_text("id,name,project,service\n" + "a" * 64 + ",legacy,test,test\n")
    settings["enrichment_tables"]["containers"]["file"]["path"] = str(csv)
    config = tmp / "vector.json"
    config.write_text(json.dumps(settings))
    subprocess.run(["vector", "validate", "--no-environment", str(config)], check=True)
    del settings["sinks"]["metrics"], settings["sources"]["vector_metrics"]
    assert set(settings["sinks"]) == {"history_security", "history_operational"}
    for name, port in zip(("security", "operational"), received):
        sink = settings["sinks"]["history_" + name]
        assert sink["endpoints"] == [f"http://history.takaya-buri.ts.net:{port}/insert/elasticsearch/"]
        assert sink["buffer"]["type"] == ("memory" if name == "operational" else "disk")
        sink["endpoints"] = [f"http://127.0.0.1:{server.server_port}/{port}/insert/elasticsearch/"]
    addresses = {}
    with ExitStack() as stack:
        for name in settings["sources"]:
            sock = stack.enter_context(socket.socket())
            sock.bind(("127.0.0.1", 0))
            addresses[name] = f"127.0.0.1:{sock.getsockname()[1]}"
            settings["sources"][name] = dict(settings["sources"]["convex"], address=addresses[name])
    config.write_text(json.dumps(settings))
    process = subprocess.Popen(["vector", "--config", str(config)])
    try:
        for _ in range(100):
            assert process.poll() is None
            try:
                with socket.create_connection(("127.0.0.1", int(addresses["convex"].split(":")[1]))):
                    break
            except OSError:
                time.sleep(.1)

        def post(name, rows):
            data = b"".join(json.dumps(row).encode() + b"\n" for row in rows)
            poller["post"]("http://" + addresses[name], data)

        common = dict(message=secret, _CMDLINE=secret, _UID="0", _COMM="sshd")
        post("journald", [common, dict(common, _TRANSPORT="audit"),
                          dict(common, CONTAINER_NAME="container"),
                          dict(common, _COMM="app", SYSLOG_IDENTIFIER="sudo", security=True)])
        post("docker", [dict(message=json.dumps(dict(log=secret, stream="stdout")),
                             file="/containers/" + "a" * 64 + "/log")])
        entry = dict(timestamp=1700000000, executionId=secret, identifier=secret,
                     logLines=[secret], error=secret, kind="Completion", udfType="Query",
                     requestId=secret, unknown=secret)
        state = str(tmp / "cursor")
        with patch.dict(poller["ship"].__globals__, post=Mock(side_effect=ValueError)):
            try:
                poller["ship"]("unused", "june-prod", [entry], state, 1)
            except ValueError:
                pass
            assert not Path(state).exists()
        data, _, _ = next(poller["batches"]("june-prod", [entry]))
        assert secret.encode() not in data
        poller["ship"]("http://" + addresses["convex"], "june-prod", [entry], state, 1)
        assert secret not in Path(state).read_text()
        for last in (poller["load_state"](state)[1], poller["legacy_identity"](entry)):
            assert poller["unshipped"]([entry, {}], last) == [{}]
        post("convex", [dict(entry, deployment="modus-gateway-prod",
                             kind=secret, executionTime=[secret], executionHash=secret)])
        for _ in range(100):
            if sum(map(len, received.values())) >= 7:
                break
            time.sleep(.1)
    finally:
        process.terminate()
        process.wait(timeout=15)
    assert sorted(e["stream"] for e in received["9428"]) == ["audit", "sshd"], received
    assert sorted(e["stream"] for e in received["9430"]) == [
        "container", "host", "june-prod", "legacy", "modus-gateway-prod"], received
    june = next(e for e in received["9430"] if e["stream"] == "june-prod")
    assert june["failed"] and len(june["executionHash"]) == 64
    print("2 security, 5 operational, no duplicate or private marker")


check_local_copies_and_monitoring()
with tempfile.TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Bulk) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    run(Path(directory), server)
