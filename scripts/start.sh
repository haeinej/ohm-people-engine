#!/bin/sh
# Dependencies live under this checkout. No login or provider traffic at startup.
set -eu
cd "$(dirname "$0")/.."
umask 077
command -v swift >/dev/null || { echo "Install the Xcode command line tools first." >&2; exit 1; }
tools="$PWD/.build/tools"
mkdir -p "$tools" .build/bridges
scratch=$(mktemp -d "$tools/setup.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

fetch() {
  echo "Downloading $1"
  curl -fsSL --retry 1 --connect-timeout 15 --max-time 360 --proto '=https' --proto-redir '=https' "$2" -o "$scratch/$1" || return 1
  found=$(shasum -a 256 < "$scratch/$1" | awk '{print $1}')
  [ "$found" = "$3" ] || { echo "Checksum mismatch for $1" >&2; return 1; }
}

prepare_go() {
  case "$(uname -m)" in
    arm64) arch=arm64; pin=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0 ;;
    x86_64) arch=amd64; pin=830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597 ;;
    *) return 1 ;;
  esac
  if [ ! -x "$tools/go/bin/go" ]; then
    fetch go.tar.gz "https://go.dev/dl/go1.27.5.darwin-$arch.tar.gz" "$pin" || return 1
    tar -xzf "$scratch/go.tar.gz" -C "$scratch" || return 1
    mv "$scratch/go" "$tools/go" || return 1
  fi
  export PATH="$tools/go/bin:$PATH"
  go version | grep -q 'go1\.27\.5 '
}

prepare_signal() {
  if [ -n "${SIGNAL_LIB_DIR:-}" ]; then return 0; fi
  [ "$(uname -m)" = arm64 ] || return 0
  if [ ! -f "$tools/libsignal_ffi.a" ]; then
    upstream="https://mau.dev/tulir/gomuks-build-docker/-/jobs"
    fetch libsignal_ffi.a "$upstream/artifacts/master/raw/libsignal_ffi.a?job=libsignal%20macos%20arm64" 081247f6b2d49a08a104e51a0db85fbb068d1aa108159ea5fb31b91e7fb3b6db || return 1
    mv "$scratch/libsignal_ffi.a" "$tools/libsignal_ffi.a" || return 1
  fi
  export SIGNAL_LIB_DIR="$tools"
}

prepare_telegram() {
  if [ ! -x .venv/bin/python3 ]; then
    py=$(command -v python3.13 || command -v python3) || return 1
    "$py" -m venv .venv || return 1
  fi
  .venv/bin/python3 -m pip --isolated install --disable-pip-version-check --no-input -r Bridges/Telegram/requirements.txt || return 1
  PATH="$PWD/.venv/bin:$PATH" ./scripts/build-workers.sh Telegram
}

if ! prepare_telegram; then
  echo "Telegram unavailable. Check Python 3.13 and the installation above." >&2
fi
export GOWORK=off GOTOOLCHAIN=local
export GOPATH="$PWD/.build/gopath" GOCACHE="$PWD/.build/go-cache"
if prepare_go; then
  if ! prepare_signal; then echo "No verified Signal archive. Continuing without Signal." >&2; fi
  for name in WhatsApp Instagram LinkedIn KakaoTalk Embedded; do
    if ! ./scripts/build-workers.sh "$name"; then
      echo "$name unavailable. Check module downloads and the error above." >&2
    fi
  done
else
  echo "Go setup failed. Check the network and the error above." >&2
fi
rm -rf "$scratch"
trap - EXIT
exec ./scripts/inbox.sh "$@"
