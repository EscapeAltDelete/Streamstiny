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

  // The function retains its context. Pass the player as data so JavaScriptCore
  // never has to compile a new wrapper containing the entire script.
  private var entryPoint: JSValue?
  private var preprocessed: (url: String, player: String)?

  func decipher(_ challenges: [String], player script: String, scriptURL: URL) async throws -> [String: String] {
    try Task.checkCancellation()
    guard !challenges.isEmpty else { return [:] }
    let solve = try runtime()
    try Task.checkCancellation()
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
    guard let response = solve.call(withArguments: [input])?.toDictionary() as? [String: Any] else {
      throw SolverError(reason: "the solver returned no readable result")
    }
    guard response["type"] as? String == "result",
      let responses = response["responses"] as? [[String: Any]],
      let first = responses.first, first["type"] as? String == "result",
      let data = first["data"] as? [String: Any]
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
      if let value = data[challenge] as? String, !value.isEmpty { decoded[challenge] = value }
    }
    return decoded
  }

  private func runtime() throws -> JSValue {
    if let entryPoint { return entryPoint }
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
    let solve = try Self.makeEntryPoint(in: context)
    entryPoint = solve
    return solve
  }

  static func makeEntryPoint(in context: JSContext) throws -> JSValue {
    guard let entryPoint = context.evaluateScript("""
      typeof jsc?.default === 'function' && (function(input) {
        try { return jsc.default(input); }
        catch (error) { return { type: "error", message: String(error && error.message || error) }; }
      })
      """), entryPoint.toBool()
    else { throw SolverError(reason: "the solver core did not load") }
    return entryPoint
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
}
