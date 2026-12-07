#!/bin/sh
set -eu

PLAYGROUND="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RUNTIME="$(CDPATH= cd -- "$PLAYGROUND/.." && pwd)"

(
  cd "$RUNTIME"
  zig build wasm -Dllvm=true
)

cp "$RUNTIME/zig-out/bin/lualike_rt_wasm.wasm" \
  "$PLAYGROUND/web/lualike_rt_wasm.wasm"

mkdir -p "$PLAYGROUND/build"
dart compile wasm "$PLAYGROUND/web/main.dart" \
  -o "$PLAYGROUND/build/main.wasm"
dart compile js "$PLAYGROUND/web/docs.dart" -o "$PLAYGROUND/build/docs.dart.js"
