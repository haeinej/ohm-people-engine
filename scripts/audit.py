"""Check the Git index, including files whose working copies have changed."""
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
ALLOWED = re.compile(
    r"(?:\.gitignore|Package\.swift|README(?:\.ko)?\.md|SECURITY\.md|"
    r"(?:Sources|Tests)/[A-Za-z0-9_]+/[A-Za-z0-9_]+\.swift|"
    r"Bridges/(?:README\.md|KakaoTalk/LICENSE\.mooo|Telegram/(?:requirements\.txt|[a-z_]+\.py)|"
    r"(?:KakaoTalk|Instagram|LinkedIn|Embedded|WhatsApp)/(?:go\.mod|go\.sum|[a-z_]+\.go))|"
    r"scripts/(?:start\.sh|worker_fixture\.py|prepare-worker\.py|probe-workers\.py|build-workers\.sh|check\.sh|demo\.sh|inbox\.sh|audit\.py|restart_test\.py))"
)
PATTERNS = {
    "local path": r"/(?:Users|home|private/var/folders)/[^/\s]+/|[A-Z]:\\Users\\",
    "email address": r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}",
    "signing material": r"-----BEGIN [A-Z ]*(?:KEY|CERTIFICATE)-----|Developer ID (?:Application|Installer):",
    "access token": r"(?:gh[pousr]_|github_pat_|xox[baprs]-|sk-(?:proj-)?|AKIA)[\w-]{16,}",
    "authorization": r"Bearer\s+[\w.=-]{12,}|https?://[^/\s]+:[^/\s]+@",
    "literal secret": r"""(?:password|api[_-]?(?:hash|key)|secret|token|sessionid|cookie|recoverykey)["']?\s*[:=]\s*["'][^"']{5,}""",
    "opaque value": r"(?<![\w])[A-Za-z0-9+/_=-]{48,}(?![\w])",
}


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def main():
    if Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve() != ROOT:
        sys.exit("Run inside the standalone engine repository.")
    entries = git("ls-files", "--stage", "-z").split(b"\0")[:-1]
    if not entries:
        sys.exit("Empty index.")
    issues = set()
    for index, row in enumerate(entries, 1):
        meta, path = row.split(b"\t", 1)
        mode, oid, stage = meta.split()
        name = path.decode("utf8", "replace")
        if (not ALLOWED.fullmatch(name) or stage != b"0"
                or mode not in (b"100644", b"100755")):
            issues.add(f"Unexpected path, conflict or file type at index entry {index}")
            continue
        data = git("cat-file", "blob", oid.decode())
        try:
            content = data.decode("utf8")
        except UnicodeError:
            issues.add(f"{name}: invalid encoding")
            continue
        if b"\0" in data or len(data) > 512 * 1024:
            issues.add(f"{name}: binary or oversized")
        for label, pattern in PATTERNS.items():
            for match in re.finditer(pattern, content, re.I):
                if name in ("scripts/build-workers.sh", "scripts/start.sh") and label == "opaque value":
                    # Exact release checksums of Signal and the two macOS Go toolchains.
                    if match.group().removeprefix("pin=") in {
                        "081247f6b2d49a08a104e51a0db85fbb" "068d1aa108159ea5fb31b91e7fb3b6db",
                        "fc3e42ad253316ca380b8c79650e5949" "a2070035240bcba14020400eef19d2b0",
                        "830cfc7aa9cac957f03908131bee2a0e" "0e5d5b22f1596e2b5dcdd8740e1ee597",
                    }:
                        continue
                line = content.count("\n", 0, match.start()) + 1
                issues.add(f"{name}:{line}: possible {label}")
    if issues:
        sys.exit("\n".join(sorted(issues)))
    print(f"Checked {len(entries)} indexed files for unexpected paths and common secrets.")


if __name__ == "__main__":
    main()
