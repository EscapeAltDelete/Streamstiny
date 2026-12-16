import Foundation

struct ChatWhisperUnread {
  let count: Int

  init(_ count: Int) { self.count = max(0, count) }

  init(counts: some Sequence<Int>) {
    self.count = counts.reduce(0) { total, count in
      let sum = total.addingReportingOverflow(max(0, count))
      return sum.overflow ? Int.max : sum.partialValue
    }
  }

  var badge: String? {
    guard count > 0 else { return nil }
    return count > 99 ? "99+" : String(count)
  }
}

// Session-only, never a copy of whispers or local command arguments.
struct ChatSentHistory {
  private(set) var messages: [String] = []
  private var cursor: Int?
  var recalled: String? { cursor.map { messages[$0] } }

  mutating func record(_ text: String, recipient: String?) {
    guard recipient == nil, !text.isEmpty, !text.hasPrefix("/") || text.hasPrefix("/me ") else { return }
    cursor = nil
    guard messages.last != text else { return }
    messages.append(text)
    if messages.count > 20 { messages.removeFirst() }
  }

  mutating func endRecall() { cursor = nil }

  // Never replace a draft. Once the recalled text is edited it is a new draft.
  mutating func move(older: Bool, draft: String) -> String? {
    guard draft.isEmpty || draft == recalled else { cursor = nil; return nil }
    let next = (cursor ?? messages.count) + (older ? -1 : 1)
    if next == messages.count { cursor = nil; return "" }
    guard messages.indices.contains(next) else { return nil }
    cursor = next
    return messages[next]
  }
}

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
