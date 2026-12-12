#!/bin/bash
# Builds DirectiveKit for release and fails if the binary can read the process environment: it names a debug
# environment variable, or it links a route to the environment or the launch arguments (the C calls, or ProcessInfo).
# A tool that fails here fails the check; an empty scan never counts as clean.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release >/dev/null
objects=()
while IFS= read -r -d '' object; do objects+=("$object"); done < <(find -L .build/release -name '*.o' -path '*DirectiveKit*' -print0)
[ "${#objects[@]}" -gt 0 ] || { echo "no release objects found" >&2; exit 1; }

names=$(strings -a "${objects[@]}")
[ -n "$names" ] || { echo "release objects gave no strings" >&2; exit 1; }
if grep -E 'PRANALI_[A-Z_]*DEBUG|DIRECTIVEKIT_[A-Z_]*DEBUG' <<<"$names"; then
  echo "release build names a debug environment variable" >&2
  exit 1
fi

symbols=$(nm -u "${objects[@]}")
[ -n "$symbols" ] || { echo "release objects gave no undefined symbols" >&2; exit 1; }
if grep -E '(^|[[:space:]])(_getenv|_secure_getenv|_environ|__NSGetEnviron|__NSGetArgv|__NSGetArgc|_OBJC_CLASS_\$_NSProcessInfo|_objc_msgSend\$processInfo)$' <<<"$symbols"; then
  echo "release build links a route to the environment or the launch arguments" >&2
  exit 1
fi
echo "release build names no debug environment variable and links no environment route (${#objects[@]} objects)"
