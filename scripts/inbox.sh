#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
swift build --product people-engine
swift run people-inbox
