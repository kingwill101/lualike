#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p build/web
cp web/*.html web/*.css web/*.js build/web/
for entry in main docs; do
  dart compile js -O2 --no-source-maps "web/$entry.dart" -o "build/web/$entry.dart.js"
  rm -f "build/web/$entry.dart.js.deps"
done
