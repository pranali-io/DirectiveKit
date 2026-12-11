#!/bin/bash
# Builds DirectiveKit for release and fails if the binary still names a debug environment variable.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release >/dev/null
objects=$(find -L .build/release -name '*.o' -path '*DirectiveKit*')
[ -n "$objects" ] || { echo "no release objects found" >&2; exit 1; }
if echo "$objects" | tr '\n' '\0' | xargs -0 strings | grep -E 'PRANALI_[A-Z_]*DEBUG|DIRECTIVEKIT_[A-Z_]*DEBUG'; then
  echo "release build names a debug environment variable" >&2
  exit 1
fi
echo "release build names no debug environment variable"
