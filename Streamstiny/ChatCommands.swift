import Foundation

extension ChatStore {
  @MainActor func command(_ raw: String, emoteCatalog: [String: URL]) async throws -> Bool {
    let parts = raw.dropFirst().split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard let name = parts.first?.lowercased() else { return false }
    let args = Array(parts.dropFirst())
    let text = args.joined(separator: " ")
    let target = args.first ?? ""
    switch name {
    case "help": system(Self.commandHelp)
    case "emotes": system(ChatComposer.emoteList(emoteCatalog))
    case "ignore":
      if args.isEmpty { system(ignored.isEmpty ? "No ignored users." : "Ignored: " + ignored.sorted().joined(separator: ", ")) }
      else {
        guard !args.contains(where: { $0.lowercased() == account?.id || users[$0.lowercased()]?.roles.contains("BOT") == true }) else {
          throw ChatInputError.invalidCommand("You can’t ignore yourself or a chat bot.")
        }
        replaceIgnored(Array(ignored.union(args.map { $0.lowercased() })))
      }
    case "unignore":
      guard !args.isEmpty else { throw ChatInputError.invalidCommand("Usage: /unignore nick") }
      replaceIgnored(Array(ignored.subtracting(args.map { $0.lowercased() })))
    case "unignoreall", "untagall":
      guard ChatComposer.confirmed(args) else { throw ChatInputError.invalidCommand("To confirm, type /\(name) yes.") }
      if name == "unignoreall" { clearIgnored(); system("Ignore list cleared.") }
      else { clearTags(); system("Tags cleared.") }
    case "highlight", "unhighlight":
      if args.isEmpty { system(highlighted.isEmpty ? "No highlighted users." : "Highlighted: " + highlighted.sorted().joined(separator: ", ")) }
      else { for nick in args { highlight(nick, enabled: name == "highlight") } }
    case "tag" where args.isEmpty, "untag" where args.isEmpty:
      system(ChatComposer.tagList(colors: tagColors, notes: tags))
    case "tag":
      let key = target.lowercased()
      if args.count == 1, let color = tagColors[key] {
        system(ChatComposer.tagList(colors: [key: color], notes: [key: tags[key] ?? ""]))
        break
      }
      guard args.count >= 2, Self.tagColorNames.contains(args[1].lowercased()) else { throw ChatInputError.invalidCommand("Usage: /tag nick color [note]") }
      let note = args.count > 2 ? args.dropFirst(2).joined(separator: " ") : tags[key] ?? ""
      tag(target, text: note, color: args[1].lowercased())
    case "untag": for nick in args { tag(nick, text: nil) }
    case "clear": clearMessages()
    case "maxlines":
      if args.isEmpty { system("Message limit: \(maximumMessages)"); break }
      guard let count = Int(target), (100...5000).contains(count) else {
        throw ChatInputError.invalidCommand("Usage: /maxlines 100–5000")
      }
      setMaximumMessages(count)
    case "timestampformat":
      if args.isEmpty { system("Current time format: " + (UserDefaults.standard.string(forKey: "chatTimestampFormat") ?? "HH:mm")); break }
      guard text.count <= 80 else { throw ChatInputError.invalidCommand("Usage: /timestampformat HH:mm") }
      UserDefaults.standard.set(text, forKey: "chatTimestampFormat")
    case "connect": await restart()
    case "embed", "e": requestedSource = try StreamSource.parse(target)
    case "postembed", "pe":
      let parsed = try? StreamSource.parse(target)
      let source = parsed ?? selectedSource
      guard let source, source.provider != .direct else {
        throw ChatInputError.invalidCommand("Select a stream or provide its URL.")
      }
      let note = parsed == nil ? text : args.dropFirst().joined(separator: " ")
      return await send("#\(source.provider.platform)/\(source.key) " + note)
    case "host", "unhost":
      guard account?.moderator == true || account?.roles.contains("HOST") == true else {
        throw ChatInputError.invalidCommand("Your account cannot host streams.")
      }
      var payload: [String: String] = [:]
      if name == "host" {
        var index = 0
        while index < args.count {
          if args[index] == "--display-name" || args[index] == "--title" {
            guard index + 1 < args.count else { throw ChatInputError.invalidCommand("A host option is missing its value.") }
            payload[args[index] == "--title" ? "title" : "displayName"] = args[index + 1]
            index += 2
          } else { payload["url"] = args[index]; index += 1 }
        }
        guard let address = payload["url"], let url = URL(string: address), url.scheme == "https", url.host != nil else {
          throw ChatInputError.invalidCommand("Usage: /host https://provider/stream [--title title] [--display-name name]")
        }
      }
      let data = try await DestinyAccount.request("/api/stream/" + name, method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
      guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any], reply["success"] as? Bool == true else {
        throw ChatInputError.invalidCommand("Destiny.gg did not accept the hosting request.")
      }
    case "hint": system("Tap a name to focus messages. Hold a name for user info. Tap deleted text to reveal it. /help lists commands.")
    case "open", "o":
      guard !target.isEmpty else { throw ChatInputError.invalidCommand("Usage: /open nick") }
      openConversation(target)
    case "exit": activeRecipient = nil
    case "message", "msg", "whisper", "w", "tell", "t", "notify":
      guard args.count >= 2 else { throw ChatInputError.invalidCommand("Usage: /w nick message") }
      return await send(args.dropFirst().joined(separator: " "), recipient: target)
    case "reply", "r":
      guard let last = lastWhisperRecipient else { throw ChatInputError.invalidCommand("No whisper to reply to.") }
      if text.isEmpty { openConversation(last) } else { return await send(text, recipient: last) }
    case "showpoll", "showvote":
      guard poll != nil else { throw ChatInputError.invalidCommand("There has not been a poll yet.") }
      showPoll()
    case "poll", "vote", "v", "spoll", "svote":
      guard account?.canPoll == true else { throw ChatInputError.invalidCommand("Your account cannot start polls.") }
      guard poll?.isOpen() != true else { throw ChatInputError.invalidCommand("A poll is already running.") }
      try await transmit("STARTPOLL", ChatPollInput.parse(text, weighted: ["spoll", "svote"].contains(name)))
    case "pollstop", "votestop", "vs":
      guard account?.canPoll == true else { throw ChatInputError.invalidCommand("Your account cannot stop polls.") }
      guard poll?.isOpen() == true else { throw ChatInputError.invalidCommand("No poll is running.") }
      try await transmit("STOPPOLL", [:])
    case "pin", "motd", "unpin", "unmotd", "broadcast", "mute", "unmute", "ban", "ipban", "unban", "subonly",
      "addphrase", "addban", "addmute", "removephrase", "removeban", "removemute", "deletephrase", "deleteban", "deletemute", "dphrase", "dban", "dmute", "reloadusers":
      guard account?.moderator == true else { throw ChatInputError.invalidCommand("This action requires a moderator role.") }
      try await transmitModerator(name, args: args)
    case "stalk", "s", "mentions", "m":
      let isMentions = ["mentions", "m"].contains(name)
      let nick = Int(target) != nil || target.isEmpty ? identity ?? "" : target
      let limit = min(100, max(1, Int(args.last ?? "") ?? 10))
      guard !nick.isEmpty else { throw ChatInputError.loginRequired }
      let escaped = nick.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?#+"))) ?? ""
      let data = try await DestinyAccount.request("/api/chat/\(isMentions ? "mentions" : "stalk")?username=\(escaped)&limit=\(limit)")
      guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any], payload["success"] as? Bool == true else {
        throw ChatInputError.invalidCommand("Message history is unavailable for this account.")
      }
      let stalk = payload["data"] as? [String: Any] ?? [:]
      let rows = isMentions ? payload["data"] as? [[String: Any]] ?? [] : stalk["lines"] as? [[String: Any]] ?? []
      for row in rows {
        system("\(row["nick"] as? String ?? nick): \(row["text"] as? String ?? "")")
      }
      if rows.isEmpty { system("No matching messages.") }
    case "baninfo":
      let data = try await DestinyAccount.request("/api/chat/me/ban")
      let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
      if value as? String == "bannotfound" { system("You have no active bans.") }
      else if let payload = value as? [String: Any] {
        system(payload["reason"] as? String ?? payload["message"] as? String ?? "Check your Destiny.gg profile for your ban status.")
      }
    case "die", "suicide", "bitly": try await transmit("DIE", ["data": ""])
    default: throw ChatInputError.invalidCommand("Unknown command /\(name). Use /help for supported commands.")
    }
    return true
  }

  private func transmitModerator(_ name: String, args: [String]) async throws {
    let text = args.joined(separator: " ")
    let target = args.first ?? ""
    switch name {
    case "pin", "motd", "broadcast":
      guard !text.isEmpty else { throw ChatInputError.invalidCommand("Provide a message.") }
      try await transmit(name == "broadcast" ? "BROADCAST" : "PIN", ["data": text])
    case "unpin", "unmotd": try await transmit("PIN", ["data": ""])
    case "mute", "unmute", "unban":
      guard !target.isEmpty else { throw ChatInputError.invalidCommand("Provide a nickname.") }
      var payload: [String: Any] = ["data": target]
      if name == "mute", args.count > 1 { payload["duration"] = try ChatPollInput.duration(args[1]) * 1_000_000_000 }
      try await transmit(name.uppercased(), payload)
    case "ban", "ipban":
      guard args.count >= 3 else { throw ChatInputError.invalidCommand("Usage: /ban nick duration reason (duration can be permanent)") }
      var payload: [String: Any] = ["nick": target, "reason": args.dropFirst(2).joined(separator: " "), "banip": name == "ipban"]
      if args[1].lowercased().hasPrefix("perm") { payload["ispermanent"] = true }
      else { payload["duration"] = try ChatPollInput.duration(args[1]) * 1_000_000_000 }
      try await transmit("BAN", payload)
    case "subonly":
      guard let argument = args.first, ["on", "off", "1", "2", "3", "4", "5"].contains(argument) else {
        throw ChatInputError.invalidCommand("Usage: /subonly on|off|1–5")
      }
      try await transmit("SUBONLY", ["data": argument == "off" ? "off" : "on", "tier": Int(argument) ?? 1])
    case "reloadusers": try await transmit("RELOADUSERS", [:])
    default:
      guard !text.isEmpty else { throw ChatInputError.invalidCommand("Provide a phrase.") }
      try await transmit(["addphrase", "addban", "addmute"].contains(name) ? "ADDPHRASE" : "REMOVEPHRASE", ["data": text])
    }
  }

  static let commandHelp = """
  /me action · /w nick message · /r message · /open nick · /exit
  /ignore [nick] · /unignore nick · /unignoreall yes
  /highlight [nick] · /unhighlight nick · /tag [nick color [note]] · /untag nick · /untagall yes
  /stalk nick [limit] · /mentions [nick] [limit] · /baninfo
  /showpoll · /poll [--hidden] [--weighted] question? option or option [30s] · /spoll · /pollstop
  /emotes · /clear · /help
  /embed URL · /postembed [URL] [message] · /maxlines 100–5000 · /timestampformat HH:mm
  Moderators: /pin, /unpin, /broadcast, /mute, /unmute, /ban, /ipban, /unban, /subonly, /addphrase, /removephrase.
  """
}
