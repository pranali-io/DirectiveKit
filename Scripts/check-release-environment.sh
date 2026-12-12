#!/bin/bash
# Builds DirectiveKit for release and fails if the library can read the process environment or the launch
# arguments: its object names a debug environment variable, or links a route to either (the C calls, Swift's
# CommandLine, or ProcessInfo, which release code does not use at all).
#
# Every step that fails, fails the check. A scan counts as clean only when grep ran and matched nothing.
set -euo pipefail
script_dir=$(dirname "$0")
cd "$script_dir/.."
swift build -c release >/dev/null
# Where this build put its products, wherever the build folder is set to be.
bin=$(swift build -c release --show-bin-path)
[ -d "$bin" ] || { echo "no release build folder at $bin" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The library's own objects only: one whole-module object, or the per-file objects of its build folder.
find -L "$bin" -type f \( -path "$bin/DirectiveKit.o" -o -path "$bin/DirectiveKit.build/*.o" \) -print0 > "$work/objects"
[ -s "$work/objects" ] || { echo "no release objects found for DirectiveKit" >&2; exit 1; }
count=$(tr -cd '\0' < "$work/objects" | wc -c | tr -d ' ')

xargs -0 strings -a < "$work/objects" > "$work/strings"
xargs -0 nm -u < "$work/objects" > "$work/symbols"
[ -s "$work/strings" ] || { echo "release objects gave no strings" >&2; exit 1; }
[ -s "$work/symbols" ] || { echo "release objects gave no undefined symbols" >&2; exit 1; }

# scan <what was found> <pattern> <file>: 1 from grep is the only clean answer.
scan() {
  local status=0
  grep -E -- "$2" "$3" || status=$?
  case "$status" in
    0) echo "release build $1" >&2; exit 1 ;;
    1) ;;
    *) echo "could not scan the release build (grep exit $status)" >&2; exit 1 ;;
  esac
}

scan "names a debug environment variable" 'PRANALI_[A-Z_]*DEBUG|DIRECTIVEKIT_[A-Z_]*DEBUG' "$work/strings"
scan "links a route to the environment or the launch arguments" \
  '(^|[[:space:]])(_getenv|_secure_getenv|_environ|__NSGetEnviron|__NSGetArgv|__NSGetArgc|_OBJC_CLASS_\$_NSProcessInfo|_\$ss11CommandLineO[0-9A-Za-z_]+)$' \
  "$work/symbols"
echo "release build names no debug environment variable and links no route to the environment or the launch arguments ($count object(s))"
