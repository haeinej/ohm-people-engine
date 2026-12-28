"""Service restart and sparse read checks on a disposable synthetic workspace."""
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import selectors
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import uuid


def launch(directory, key):
    process = subprocess.Popen(
        [sys.argv[1], "--workspace", str(directory)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    process.stdin.write(key)
    process.stdin.flush()
    return process


def request(process, query, version=1):
    tag = str(uuid.uuid4()).upper()
    request = dict(version=version, id=tag, query=query)
    process.stdin.write(json.dumps(request).encode() + b"\n")
    process.stdin.flush()
    with selectors.DefaultSelector() as poller:
        poller.register(process.stdout, selectors.EVENT_READ)
        if not poller.select(timeout=15):
            raise TimeoutError("Unresponsive engine")
    row = json.loads(process.stdout.readline())
    assert row["id"] == tag and row["version"] == 1
    return row["result"]


def refused(directory, key):
    with launch(directory, key) as child:
        output, _ = child.communicate(timeout=10)
        assert child.returncode != 0 and not output


def stop(process):
    if process.poll() is None:
        process.kill()
    process.wait(timeout=10)


def check(folder):
    key = os.urandom(32)
    event = dict(network="Telegram", owner="A", conversation="chat", name="Demo",
                 message="1", at=42, mine=False, text="synthetic private message")
    recent = dict(event, message="2", at=43, text="synthetic inbox preview")
    with launch(folder, key) as first:
        try:
            assert "failure" in request(first, {"conversations": {}}, version=2)
            assert "saved" in request(first, {"ingest": event})
            refused(folder, key)
            revision = request(first, {"ingest": recent})["saved"]
        finally:
            stop(first)
    refused(folder, os.urandom(32))
    with launch(folder, key) as second:
        try:
            assert request(second, {"ingest": event})["saved"] == revision
            assert "failure" in request(second, {"ingest": dict(event, owner="B")})
            assert "failure" in request(second, {"ingest": dict(event, text="replacement")})
            routes = request(second, {"conversations": {}})["conversations"]["_0"]
            assert len(routes) == 1
            route = routes[0]["route"]
            page = request(second, {"messages": dict(route=route, limit=1)})["messages"]["_0"]
            assert len(page) == 1 and page[0]["text"] == recent["text"]
            query = {"messages": dict(route=route, before=page[0]["cursor"], limit=50)}
            older = request(second, query)["messages"]["_0"]
            assert len(older) == 1 and older[0]["text"] == event["text"]
            assert "failure" in request(second, {"messages": dict(route=route, limit=201)})
        finally:
            stop(second)
    for path in folder.iterdir():
        data = path.read_bytes()
        assert event["text"].encode() not in data and recent["text"].encode() not in data

    # Corrupt only the older synthetic row. Startup and the newest page must
    # remain independent of its ciphertext. Requesting that row must fail.
    disk_id = hashlib.sha256(json.dumps([older[0]["cursor"]["id"]]).encode()).hexdigest()
    with closing(sqlite3.connect(folder / "people-v2.sqlite")) as database, database:
        changed = database.execute(
            "UPDATE messages SET body=zeroblob(length(body)) WHERE room=? AND mid=?",
            (route, disk_id),
        )
        assert changed.rowcount == 1
    with launch(folder, key) as third:
        try:
            assert request(third, {"conversations": {}})["conversations"]["_0"] == routes
            assert request(third, {"messages": dict(route=route, limit=1)})["messages"]["_0"] == page
            match = {"messages": dict(route=route, limit=1, search="preview")}
            assert request(third, match)["messages"]["_0"] == page
            # Even a large agent page must avoid decrypting out-of-scope rows.
            grant = {"agent": "reader", "scope": {"conversation": {"_0": routes[0]["chat"]}},
                     "from": 43, "to": 44, "expires": int(time.time() * 1000) + 60_000}
            token = request(third, {"allow": grant})["allowed"]["token"]
            scoped = dict(agent="reader", token=token, route=route, limit=200, search="synthetic")
            assert request(third, {"agentPage": scoped})["messages"]["_0"] == page
            assert "failure" in request(third, query)
            assert "failure" in request(third, {"messages": dict(route=route, limit=2)})
            assert "failure" in request(third, {"ingest": event})
            # Appending should not read, replace or discard unrelated history.
            incoming = dict(event, message="3", at=44, text="synthetic live event")
            saved = request(third, {"ingest": incoming})["saved"]
            assert request(third, {"ingest": recent})["saved"] == saved
            latest = request(third, {"messages": dict(route=route, limit=2)})["messages"]["_0"]
            assert [item["text"] for item in latest] == [incoming["text"], recent["text"]]
            assert "failure" in request(third, query)
        finally:
            stop(third)
    # Listing conversations must still work when no body can be decrypted.
    with closing(sqlite3.connect(folder / "people-v2.sqlite")) as database, database:
        database.execute("UPDATE messages SET body=zeroblob(length(body))")
    with launch(folder, key) as fourth:
        try:
            assert request(fourth, {"conversations": {}})["conversations"]["_0"] == routes
            assert "failure" in request(fourth, {"messages": dict(route=route, limit=1)})
        finally:
            stop(fourth)


if __name__ == "__main__":
    with TemporaryDirectory() as raw:
        folder = Path(raw).resolve()
        check(folder)
    print("SIGKILL after commit, restart, off-window replay, second writer, wrong owner, key and version checks OK")
    print("Metadata-only open, isolated latest page, scoped search and insert beside damaged history OK")
