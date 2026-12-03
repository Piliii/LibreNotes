#!/usr/bin/env bash
# Builds librenotes-cli (cli/) as one native binary, versioned with the app.
#   scripts/build-cli.sh [output path]   (default: dist/librenotes-cli)
# Needs `dart` on PATH (it ships in the Flutter SDK).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$REPO_ROOT/dist/librenotes-cli}"
VERSION="$(grep '^version:' "$REPO_ROOT/clients/app/pubspec.yaml" | sed 's/version: //;s/+.*//')"

echo "==> Building librenotes-cli (v${VERSION})…"
mkdir -p "$(dirname "$OUT")"
cd "$REPO_ROOT/cli"
dart pub get --enforce-lockfile
dart compile exe -DLIBRENOTES_VERSION="$VERSION" bin/lnotes.dart -o "$OUT"
echo "    → $OUT"
