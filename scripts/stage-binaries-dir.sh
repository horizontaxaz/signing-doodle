#!/usr/bin/env bash
# stage-binaries-dir.sh <version> <source-dir> <staging-dir>
# Arranges signed release assets into the layout expected by Breeze's
# binaries-init image and BINARY_SOURCE=local volume:
#   <staging-dir>/VERSION
#   <staging-dir>/release-artifact-manifest.json
#   <staging-dir>/release-artifact-manifest.json.ed25519
#   <staging-dir>/agent/*
#   <staging-dir>/viewer/*
#   <staging-dir>/helper/*
set -euo pipefail

VERSION="${1:?usage: stage-binaries-dir.sh <version> <source-dir> <staging-dir>}"
SRC_DIR="${2:?usage: stage-binaries-dir.sh <version> <source-dir> <staging-dir>}"
STAGING_DIR="${3:?usage: stage-binaries-dir.sh <version> <source-dir> <staging-dir>}"

rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/agent" "$STAGING_DIR/viewer" "$STAGING_DIR/helper"

for required in release-artifact-manifest.json release-artifact-manifest.json.ed25519; do
  if [ ! -s "$SRC_DIR/$required" ]; then
    echo "::error::missing required manifest file in $SRC_DIR: $required" >&2
    exit 1
  fi
  cp "$SRC_DIR/$required" "$STAGING_DIR/$required"
done

printf '%s\n' "${VERSION#v}" > "$STAGING_DIR/VERSION"

shopt -s nullglob
for path in "$SRC_DIR"/*; do
  [ -f "$path" ] || continue
  name="$(basename "$path")"
  case "$name" in
    checksums.txt|release-artifact-manifest.json|release-artifact-manifest.json.ed25519|release-artifact-manifest.json.minisig)
      continue
      ;;
    *-unsigned|*-unsigned.*)
      echo "::error::refusing to stage unsigned signing input: $name" >&2
      exit 1
      ;;
    breeze-viewer-*|latest.json)
      cp "$path" "$STAGING_DIR/viewer/$name"
      ;;
    breeze-helper-*)
      cp "$path" "$STAGING_DIR/helper/$name"
      ;;
    *)
      cp "$path" "$STAGING_DIR/agent/$name"
      ;;
  esac
done

chmod -R a+rX "$STAGING_DIR"
find "$STAGING_DIR" -type f | sort
