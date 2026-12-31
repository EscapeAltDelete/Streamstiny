#!/bin/bash
set -euo pipefail
sources=(Streamstiny/{ChatModels,ChatProtocol,HLSPlaylist,TwitchAdPlaylist,PlaylistGateway,StreamSource,PlaybackResolver,PlaybackControls,PlaybackStatus,YouTubeResolver,YouTubeNSolver,TwitchResolver}.swift)
sources+=(Streamstiny/{ChatAssets,ChatAssetLoader,ChatImageFormat,ChatHTML,ChatLinks,EmoteStore,AssetDownloadQueue,ChatComposer,ChatUserRoster}.swift)
output="${RUNNER_TEMP:-/tmp}/streamstiny-regression-tests"
# This executable is always built from scratch. Parse the module once instead
# of launching a frontend per primary file. Keep assertions on in these tests.
time xcrun swiftc -swift-version 5 -parse-as-library -whole-module-optimization -Onone \
  -num-threads "$(sysctl -n hw.logicalcpu)" "${sources[@]}" Tests/*.swift -o "$output"
time "$output"
