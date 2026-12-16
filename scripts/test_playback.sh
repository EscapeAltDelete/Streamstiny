#!/bin/bash
set -euo pipefail
sources=(Streamstiny/{ChatModels,ChatProtocol,HLSPlaylist,TwitchAdPlaylist,PlaylistGateway,StreamSource,PlaybackResolver,PlaybackControls,PlaybackStatus,YouTubeResolver,TwitchResolver}.swift)
# Also permits checking historical references with the same benchmark tooling.
if [ -f Streamstiny/ChatAssets.swift ]; then
  sources+=(Streamstiny/{ChatAssets,ChatAssetLoader,ChatImageFormat,ChatHTML,ChatLinks,EmoteStore,AssetDownloadQueue}.swift)
fi
if [ -f Streamstiny/ChatComposer.swift ]; then sources+=(Streamstiny/ChatComposer.swift); fi
if [ -f Streamstiny/ChatUserRoster.swift ]; then sources+=(Streamstiny/ChatUserRoster.swift); fi
output="${RUNNER_TEMP:-/tmp}/streamstiny-regression-tests"
# This executable is always built from scratch. Parse the module once instead
# of launching a frontend per primary file. Keep assertions on in these tests.
time xcrun swiftc -swift-version 5 -parse-as-library -whole-module-optimization -Onone \
  -num-threads "$(sysctl -n hw.logicalcpu)" "${sources[@]}" Tests/*.swift -o "$output"
time "$output"
