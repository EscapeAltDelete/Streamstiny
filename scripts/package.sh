#!/bin/bash
set -euo pipefail
stage=$(mktemp -d "${TMPDIR:-/tmp}/streamstiny-package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload"
cp -R build/device/Build/Products/Release-iphoneos/Streamstiny.app "$stage/Payload/"
app="$stage/Payload/Streamstiny.app"
test -f "$app/Streamstiny"
if [ -d "$app/Frameworks" ]; then
  # Xcode embeds empty dylibs for statically linked SwiftPM frameworks.
  shopt -s nullglob
  binaries=("$app/Streamstiny" "$app"/Frameworks/*.dylib)
  set --
  for framework in "$app"/Frameworks/*.framework; do
    name=${framework##*/}
    binary="$framework/${name%.framework}"
    sections=$(xcrun otool -arch arm64 -l "$binary")
    resources=$(find "$framework" -type f ! -path "$binary" \
      ! -path "$framework/Info.plist" ! -path "$framework/_CodeSignature/CodeResources" -print)
    if [ -z "$resources" ] && awk '
      $1 == "sectname" { sections++ }
      $1 == "size" && $2 !~ /^0x0+$/ { data = 1 }
      END { exit !(sections && !data) }
    ' <<< "$sections"; then
      set -- "$@" "$framework"
    else
      binaries+=("$binary")
    fi
  done
  if [ "$#" -gt 0 ]; then
    linked=$(xcrun otool -arch arm64 -L "${binaries[@]}")
    for framework; do
      name=${framework##*/}
      if [[ "$linked" != *"/$name/"* ]]; then
        rm -r "$framework"
      fi
    done
  fi
  while IFS= read -r -d '' component; do
    codesign --force --sign - "$component"
  done < <(find "$app/Frameworks" -depth \( -name '*.framework' -o -name '*.dylib' \) -print0)
fi
codesign --force --sign - --entitlements scripts/Streamstiny.entitlements "$app"
codesign --verify --deep --strict "$app"
(cd "$stage" && zip -q -r -9 Streamstiny.tipa Payload)
python3 scripts/validate_ipa.py "$stage/Streamstiny.tipa" "${APP_VERSION:-0.0.1}"
mv -f "$stage/Streamstiny.tipa" build/Streamstiny.tipa
