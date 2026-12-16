import Foundation

// Keep composer-only actions local. A /w command with an explicit recipient
// still sends its message verbatim, even if the body starts with a slash.
enum ChatComposer {
  enum WhisperAction { case send, exit, rejectCommand }

  static func whisperAction(_ text: String) -> WhisperAction {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("/") else { return .send }
    if trimmed.lowercased() == "/exit" { return .exit }
    return trimmed.hasPrefix("/me ") ? .send : .rejectCommand
  }

  private static let general = [
    "/help", "/me", "/w", "/reply", "/open", "/exit", "/emotes", "/ignore", "/unignore", "/unignoreall",
    "/highlight", "/unhighlight", "/tag", "/untag", "/untagall", "/showpoll", "/showvote", "/stalk", "/mentions",
    "/baninfo", "/embed", "/postembed", "/maxlines", "/timestampformat", "/clear", "/connect", "/hint",
    "/message", "/msg", "/whisper", "/tell", "/notify", "/r", "/o", "/t", "/s", "/m", "/e", "/pe",
    "/die", "/suicide", "/bitly",
  ]
  private static let polls = ["/poll", "/pollstop", "/vote", "/votestop", "/spoll", "/svote", "/v", "/vs"]
  private static let moderation = [
    "/pin", "/unpin", "/motd", "/unmotd", "/broadcast", "/mute", "/unmute", "/ban", "/ipban", "/unban",
    "/subonly", "/reloadusers", "/addphrase", "/addban", "/addmute", "/removephrase", "/removeban", "/removemute",
    "/deletephrase", "/deleteban", "/deletemute", "/dphrase", "/dban", "/dmute",
  ]

  static func completions(_ prefix: String, account: ChatUser?, whisper: Bool) -> [String] {
    let needle = prefix.lowercased()
    if whisper { return ["/exit", "/me"].filter { $0.hasPrefix(needle) } }
    var matches = general.filter { $0.hasPrefix(needle) }
    if account?.canPoll == true { matches += polls.filter { $0.hasPrefix(needle) } }
    if account?.moderator == true { matches += moderation.filter { $0.hasPrefix(needle) } }
    if account?.moderator == true || account?.roles.contains("HOST") == true {
      matches += ["/host", "/unhost"].filter { $0.hasPrefix(needle) }
    }
    return matches
  }

  static func confirmed(_ args: [String]) -> Bool {
    args.count == 1 && ["y", "yes"].contains(args[0].lowercased())
  }

  static func emoteList(_ catalog: [String: URL]) -> String {
    // Punctuation on every token keeps this a list of names, not an image download for every emote.
    catalog.isEmpty ? "The emote list isn’t loaded yet." : "Emotes: " + catalog.keys.sorted().joined(separator: ", ") + "."
  }

  static func tagList(colors: [String: String], notes: [String: String]) -> String {
    let names = Set(colors.keys).union(notes.keys).sorted()
    if names.isEmpty { return "No tagged users." }
    return names.map { name in
      let note = notes[name] ?? ""
      return "\(name) (\(colors[name] ?? "blue"))" + (note.isEmpty ? "" : " \(note)")
    }.joined(separator: "\n")
  }
}
