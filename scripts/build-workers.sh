#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 077
export GOWORK=off GOTOOLCHAIN=local
out="$PWD/.build/bridges"
mkdir -p "$out"
if [ "$#" = 0 ]; then
  echo "Choose one or more of Telegram Instagram LinkedIn WhatsApp KakaoTalk Embedded" >&2
  exit 2
fi
for name in "$@"; do (
  case "$name" in
    Telegram)
      cd Bridges/Telegram
      py=$(command -v python3)
      "$py" -B -m unittest discover -p 'test_*.py'
      printf '%s\n' '{"action":"probe"}' | "$py" -B telegram_worker.py | grep -q '"ready"'
      echo "Telegram worker ready"
      exit 0 ;;
    Instagram|LinkedIn|WhatsApp|KakaoTalk|Embedded) ;;
    *) echo "Unknown worker" >&2; exit 2 ;;
  esac
  cd "Bridges/$name"
  set -- -trimpath -mod=readonly -buildvcs=false
  if [ "$name" = Embedded ]; then
    if [ -n "${SIGNAL_LIB_DIR:-}" ]; then
      case "$SIGNAL_LIB_DIR" in /*) ;; *) exit 2;; esac
      digest=$(shasum -a 256 < "$SIGNAL_LIB_DIR/libsignal_ffi.a" | awk '{print $1}')
      if [ "$digest" != "081247f6b2d49a08a104e51a0db85fbb068d1aa108159ea5fb31b91e7fb3b6db" ]; then
        echo "Unrecognized Signal library" >&2; exit 1
      fi
      export LIBRARY_PATH="$SIGNAL_LIB_DIR"
      set -- "$@" -tags goolm,people_signal
    else
      echo "Building seven embedded providers without the optional Signal library"
      set -- "$@" -tags goolm
    fi
  fi
  if [ "$name" = Embedded ] || [ "$name" = KakaoTalk ]; then
    scratch=$(mktemp -d "$out/prepare.XXXXXXXX")
    trap 'chmod -R u+w "$scratch" && rm -rf "$scratch"' EXIT
    python3 ../../scripts/prepare-worker.py "$scratch"
    set -- "$@" "-modfile=$scratch/worker.mod"
  fi
  go test "$@" -timeout 120s .
  go build "$@" -o "$out/$name" .
  if [ "$name" = Embedded ]; then
    rm -f "$out/signal.enabled"
    if [ -n "${SIGNAL_LIB_DIR:-}" ]; then touch "$out/signal.enabled"; fi
  fi
  python3 ../../scripts/probe-workers.py "$name"
  echo "$name worker ready"
); done
