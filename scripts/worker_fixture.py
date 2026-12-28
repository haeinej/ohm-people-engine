#!/usr/bin/python3
"""A disposable local peer for --check-live. No network or system accounts."""
import json
from pathlib import Path
import sys

name = Path(sys.argv[0]).name
stream = sys.stdin.buffer
account = "sample"


def emit(**row):
    print(json.dumps(row), flush=True)


def read():
    return json.loads(stream.readline())


if name in ("telegram_worker.py", "Instagram", "LinkedIn"):
    request = read()
    auth = {"owner": account}
    if name == "Instagram":
        auth = {"ds_user_id": account}
    if request.get("action") == "login":
        emit(state="qr", url="sample")
        emit(state="password")
        assert read()["password"]
        emit(state="saved", owner=account, session=auth)
    elif "login" in request:
        emit(session=auth)
    elif "send" in request or "operation" in request:
        send = request.get("send") or request["operation"]
        assert send["target"] == "room" and send["text"] == "test" and request["session"] == auth
        emit(sent=True)
    else:
        assert request["session"] == auth
        item = dict(id="one", text="hello", at=1000, mine=False)
        emit(owner=account, session=auth, complete=True,
             chats=[dict(id="room", title="Example", group=False, messages=[item])])
else:
    if name == "KakaoTalk":
        assert len(stream.read(32)) == 32
    else:
        assert len(stream.readline().strip()) == 44
    if name == "Embedded" and sys.argv[2] in ("slack", "bluesky", "meta", "reddit", "twitter"):
        emit(kind="input", fields=[dict(ID="name", Name="User", Type="username", Default="", Optional=False)])
        assert read()["input"]["name"] == "sample"
    else:
        emit(kind="display", hint="qr", display="local")
    emit(kind="identity", account=account)
    if name == "KakaoTalk":
        assert read()["kind"] == "resume"
    emit(kind="chat", chat=dict(ID="room", Title="Example", Group=False,
         Messages=[dict(ID="one", Time=1, Mine=False, Body="hello")]))
    for line in stream:
        command = json.loads(line)
        assert command["kind"] == "send" and command["to"] == "room" and command["body"] == "test"
        emit(kind="sent", request="wrong")
        emit(kind="sent", request=command["request"])
        emit(kind="chat", chat=dict(ID="room", Title="Example", Group=False,
             Messages=[dict(ID="two", Time=2, Mine=True, Body="test")]))
