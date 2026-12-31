import Foundation
import JavaScriptCore

// Decipher locked n-parameters by running YouTube's own web player script
// through the bundled solver core. One persistent JavaScriptCore context
// serves the whole player view, and each script's preprocessed form is
// reused so recoveries skip the multi-millisecond parse.
actor YouTubeNSolver {
  struct SolverError: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { "The n-solver failed: \(reason)" }
  }

  // The core resolves its parser and generator through CommonJS require.
  // The UMD bundles publish meriyah and astring as globals; this shim feeds
  // them to the core exactly as the vendored Node entry point does.
  private static let shim = """
    var lib = { meriyah: meriyah, astring: astring };
    function require(name) {
      const result = (lib?.lib ?? lib)[name];
      if (!result) { throw new Error('Missing library: ' + name); }
      return result;
    }
    if (typeof structuredClone !== 'function') {
      function structuredClone(value) { return JSON.parse(JSON.stringify(value)); }
    }
    """

  private var context: JSContext?
  private var preprocessed: (url: String, player: String)?

  func decipher(_ challenges: [String], player script: String, scriptURL: URL) async throws -> [String: String] {
    try Task.checkCancellation()
    guard !challenges.isEmpty else { return [:] }
    let context = try runtime()
    let key = scriptURL.absoluteString
    var input: [String: Any] = ["requests": [["type": "n", "challenges": challenges]]]
    if let cached = preprocessed, cached.url == key {
      input["type"] = "preprocessed"
      input["preprocessed_player"] = cached.player
    } else {
      input["type"] = "player"
      input["player"] = script
      input["output_preprocessed"] = true
    }
    let response = try evaluate(context, input)
    guard response["type"] as? String == "result",
      let responses = response["responses"] as? [[String: Any]],
      let first = responses.first, first["type"] as? String == "result",
      let data = first["data"] as? [String: String]
    else {
      throw SolverError(reason: response["message"] as? String ?? "unexpected solver response")
    }
    // Keep the preprocessed script for later recoveries of this same player.
    if input["type"] as? String == "player", let player = response["preprocessed_player"] as? String {
      preprocessed = (key, player)
    }
    // Challenges the solver did not answer are simply absent; the caller
    // drops any track whose locked n stayed locked.
    var decoded: [String: String] = [:]
    for challenge in challenges {
      if let value = data[challenge], !value.isEmpty { decoded[challenge] = value }
    }
    return decoded
  }

  private func runtime() throws -> JSContext {
    if let context { return context }
    guard let machine = JSVirtualMachine(), let context = JSContext(virtualMachine: machine) else {
      throw SolverError(reason: "JavaScriptCore is unavailable")
    }
    // Bundled under their vendored names; the core itself is loaded after
    // the shim so its require calls find the UMD globals.
    for name in ["meriyah.umd.min", "astring.min"] {
      try load(context, name)
    }
    context.evaluateScript(Self.shim)
    try load(context, "yt.solver.core")
    guard let probe = context.evaluateScript("typeof jsc?.default === 'function'"),
      probe.toBool()
    else { throw SolverError(reason: "the solver core did not load") }
    self.context = context
    return context
  }

  private func load(_ context: JSContext, _ name: String) throws {
    guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
      let source = try? String(contentsOf: url, encoding: .utf8)
    else { throw SolverError(reason: "missing bundled \(name).js") }
    // evaluateScript only returns nil when the script throws. The UMD
    // bundles complete as undefined (astring's IIFE returns nothing, and
    // the core ends in a var declaration), so a loaded script's value is
    // present but not necessarily truthy — checking truthiness rejected
    // every bundle and silently dropped every deciphered 4K track.
    guard context.evaluateScript(source) != nil else {
      throw SolverError(reason: "\(name).js failed to load")
    }
  }

  // The input travels as a JSON literal; the output travels back as JSON so
  // no JavaScriptCore value ever crosses into Swift beyond one string.
  private func evaluate(_ context: JSContext, _ input: [String: Any]) throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: input)
    let source = """
      (function() {
        var input = \(String(decoding: data, as: UTF8.self));
        try { return JSON.stringify(jsc.default(input)); }
        catch (error) { return JSON.stringify({ type: "error", message: String(error && error.message || error) }); }
      })()
      """
    guard let value = context.evaluateScript(source), let text = value.toString(),
      let result = text.data(using: .utf8),
      let response = try JSONSerialization.jsonObject(with: result) as? [String: Any]
    else { throw SolverError(reason: "the solver returned no readable result") }
    return response
  }
}
