"""No pairing, sign-in, network request or access to an existing profile."""
import base64
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
from tempfile import TemporaryDirectory


def probe(executable, args, payload, root):
    result = subprocess.run(
        [str(executable), *args], input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={"HOME": str(root), "PATH": "/usr/bin:/bin", "PEOPLE_PROFILE": str(root),
             "PEOPLE_PAIR": "0", "LANG": "en_US.UTF-8"},
        cwd=root, timeout=30, check=False,
    )
    try:
        return json.loads(result.stdout)
    except ValueError:
        raise SystemExit(f"{executable.name}: invalid offline response") from None


def check(name):
    directory = Path(__file__).resolve().parents[1] / ".build" / "bridges"
    if name not in {"Instagram", "LinkedIn", "KakaoTalk", "WhatsApp", "Embedded"}:
        raise SystemExit("Unknown worker")
    binary = directory / name
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        key = os.urandom(32)
        if name in ("Instagram", "LinkedIn"):
            args = ["sync"] if name == "Instagram" else []
            if probe(binary, args, b"{}\n", root).get("error") != "login":
                raise SystemExit("Expected refusal without login")
        elif name == "Embedded":
            networks = ["gmessages", "line", "meta", "slack", "bluesky", "reddit", "twitter"]
            if os.environ.get("SIGNAL_LIB_DIR"):
                networks.append("signal")
            for network in networks:
                if probe(binary, ["--probe", network], b"", root).get("kind") != "ready":
                    raise SystemExit(f"Unsupported provider initialization: {network}")
        elif name == "KakaoTalk":
            file = root / "device.enc"
            if probe(binary, [str(file), "probe"], key, root).get("kind") != "ready":
                raise SystemExit("Test device store unavailable")
            data = file.read_bytes()
            if not data or b"Test Mac" in data or key in data:
                raise SystemExit("Test device state exposed")
        elif name == "WhatsApp":
            result = probe(binary, ["--orbit"], base64.b64encode(key[:10]) + b"\n", root)
            if result.get("kind") != "storage_error":
                raise SystemExit("Expected refusal with a truncated device key")
            # Hold stdin open just as the host would. EOF cancels the worker.
            with subprocess.Popen([str(binary), "--orbit"], cwd=root, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  env={"HOME": str(root), "PEOPLE_PROFILE": str(root),
                                       "PEOPLE_PAIR": "0", "PATH": "/usr/bin:/bin"}) as worker:
                try:
                    worker.stdin.write(base64.b64encode(key) + b"\n")
                    worker.stdin.flush()
                    with selectors.DefaultSelector() as poll:
                        poll.register(worker.stdout, selectors.EVENT_READ)
                        if not poll.select(15) or json.loads(worker.stdout.readline()).get("kind") != "failed":
                            raise SystemExit("Expected refusal to pair without explicit opt-in")
                finally:
                    if worker.poll() is None:
                        worker.kill()
    print(f"{name} offline checks passed")


if __name__ == "__main__":
    for name in sys.argv[1:]:
        check(name)
