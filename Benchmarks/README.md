# Chat and runtime benchmarks

Run [Benchmark Destiny chat](../.github/workflows/chat-benchmark.yml) on `main`.
The workflow builds an isolated test host from production sources and uploads
the results as the `chat-benchmark` artifact.

- Use `platform=catalyst` for chat performance and process memory samples.
  Supply a commit SHA in `baseline_ref` to compare two revisions on the same runner.
  Both revisions must use the WebKit renderer, `ChatAssetLoader` and the scroll-to-bottom
  button. Enable `shared_assets` to use the current asset loader for both.
- Use `platform=simulator` for iOS checks. Enable `include_player` to exercise
  the player and settings. The iOS 18.5 [WebKit workaround](https://bugs.webkit.org/show_bug.cgi?id=293831)
  applies only to the test host.
- Leave `test_filter` empty for the full suite, or specify an XCTest class or test.

Both platforms run [the Swift benchmark](Runtime/RuntimeBenchmarks.swift) for
chat escaping, message formatting and Twitch playlist parsing. To run it alone
on macOS, use `bash scripts/benchmark_runtime.sh` from the repository root.
The `RUNTIME_BENCHMARK` line contains cold timings, warm samples and a checksum.

## Browser checks

Install the test dependencies with `npm ci --prefix scripts` and set `CHROMIUM`
to your Chromium executable. Run `node scripts/test_chat_window.cjs` and
`node scripts/test_chat_emotes.cjs` for offline checks.

For live catalog and rendering checks, run `node scripts/test_chat_renderer.cjs`.
Set `CHAT_RESULTS_DIR` to choose where to save assets, screenshots and measurements.
