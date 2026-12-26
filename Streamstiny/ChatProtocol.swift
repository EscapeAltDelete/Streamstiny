import Foundation

struct ChatMessage: Identifiable, Equatable, Sendable {
  let id: String
  let user: ChatUser
  var nick: String { user.nick.isEmpty ? "System" : user.nick }
  let text: String
  let timestamp: Double
  var features: [String] { user.features }
  var roles: [String] { user.roles }
  let whisper: Bool
  let kind: String
  let heading: String?
  let board: [[Int]]?
  struct Contributor: Equatable, Sendable { let name: String; let amount: Int }
  let contributors: [Contributor]
  let audio: URL?
  let messageID: Int?
  let recipient: String?
  var userID: Int? { user.userID }
  let eventExpiry: Date?
  let spotlightKey: String?
  let spotlightedBy: String?
  var comboNicks: [String] = []
  var removed = false

  var actionBody: Substring? {
    guard text.first == "/", text.prefix(4).lowercased() == "/me " else { return nil }
    return text.dropFirst(4)
  }

  private var emoteText: String {
    let value = actionBody.map(String.init) ?? text
    return value.first?.isWhitespace == true || value.last?.isWhitespace == true
      ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
  }

  func accessibilityLabel(title: String, hidden: Bool) -> String {
    if hidden { return "\(title): Message deleted. Tap to reveal." }
    if comboNicks.count > 1 { return "\(comboNicks.count)-message \(emoteText) combo" }
    return "\(title): \(text)"
  }

  // Only consecutive eligible public messages with the same single emote join.
  // Keep the first row as the stable anchor, including its author and actions.
  static func combiningEmotes(_ messages: [Self], after tail: Self? = nil, canUse: (String, ChatUser) -> Bool) -> [Self] {
    var result: [Self] = []
    result.reserveCapacity(messages.count)
    var previousEmote = tail.flatMap { $0.comboNicks.isEmpty ? nil : $0.emoteText }
    for message in messages {
      if message.kind == "MSG", !message.whisper, !message.removed {
        let word = message.emoteText
        if canUse(word, message.user) {
          if word == previousEmote {
            if result.isEmpty, let tail { result.append(tail) }
            result[result.count - 1].comboNicks.append(message.nick)
          } else {
            var entry = message
            entry.comboNicks = [message.nick]
            result.append(entry)
          }
          previousEmote = word
          continue
        }
      }
      previousEmote = nil
      result.append(message)
    }
    return result
  }

  init(payload: [String: Any], whisper: Bool = false, kind: String = "MSG", recipient: String? = nil) {
    let author = payload["user"] as? [String: Any]
      ?? (payload["user"] as? String).map { ["nick": $0] } ?? payload
    let user = ChatUser(author)
    self.user = user
    let nick = user.nick.isEmpty ? "System" : user.nick
    text = payload["data"] as? String ?? ""
    timestamp = payload["timestamp"] as? Double ?? Date().timeIntervalSince1970 * 1000
    self.whisper = whisper
    self.kind = kind
    self.recipient = recipient
    spotlightKey = payload["key"] as? String
    spotlightedBy = payload["spotlightedBy"] as? String
    if let expiry = payload["expirationTimestamp"] as? Double, expiry.isFinite {
      eventExpiry = Date(timeIntervalSince1970: expiry / 1000)
    } else { eventExpiry = nil }
    messageID = payload["messageid"] as? Int
    id = payload["uuid"] as? String ?? messageID.map { "whisper:\($0)" }
      ?? "\(kind):\(timestamp):\(nick):\(text):\(recipient ?? "")"
    let matrix = payload["characters"] as? [[Int]]
    board = matrix?.count == 6 && matrix?.allSatisfy({ $0.count == 22 }) == true ? matrix : nil
    contributors = Array((payload["contributors"] as? [[String: Any]] ?? []).prefix(20)).compactMap { entry in
      guard let name = entry["name"] as? String, let amount = entry["amountCents"] as? Int else { return nil }
      return Contributor(name: name, amount: amount)
    }
    let tier = payload["tierLabel"] as? String ?? "Tier \(payload["tier"] as? Int ?? 1)"
    switch kind {
    case "SUBSCRIPTION":
      let streak = payload["streak"] as? Int ?? 0
      heading = "\(nick) subscribed · \(tier)" + (streak > 0 ? " · \(streak) months" : "")
    case "GIFTSUB":
      let target = (payload["recipient"] as? [String: Any])?["nick"] as? String ?? "a user"
      heading = "\(nick) gifted \(target) a \(tier) subscription"
    case "MASSGIFT": heading = "\(nick) gifted \(payload["quantity"] as? Int ?? 0) \(tier) subscriptions"
    case "DONATION": heading = "\(nick) donated $" + String(format: "%.2f", (payload["amount"] as? Double ?? 0) / 100)
    case "BROADCAST": heading = user.nick.isEmpty || user.nick == "System" ? "Announcement" : "Announcement · \(nick)"
    case "XPOST": heading = "Cross-post · \(nick)"
    case "SPOTLIGHT": heading = "Spotlight · \(nick)"
    case "VESTABOARD_LEAD", "VESTABOARD_HOURLY", "VESTABOARD_RESET":
      let submitter = payload["submitter"] as? String ?? ""
      let amount = String(format: "%.2f", (payload["total"] as? Double ?? 0) / 100)
      heading = submitter.isEmpty ? "Vestaboard auction" : "Vestaboard · \(submitter) · $\(amount)"
    case "SYSTEM", "COMMAND": heading = "Chat"
    case "ERROR": heading = "Error"
    default: heading = nil
    }
    audio = (payload["audio"] as? String).flatMap(URL.init(string:)).flatMap {
      $0.scheme == "https" && $0.host != nil ? $0 : nil
    }
  }
}

enum ChatEvent: Sendable {
  case identity(ChatUser?)
  case updateUser(ChatUser)
  case message(ChatMessage)
  case history([ChatEvent])
  case paidEvents([ChatMessage])
  case spotlights([ChatMessage])
  case unspotlight(String)
  case removeEvent(String)
  case error(ChatServerError)
  case ping(String)
  case moderation(command: String, actor: String, target: String, duration: Double, timestamp: Double)
  case pinned(ChatMessage?)
  case names([ChatUser])
  case presence(joined: [ChatUser], removed: [String])
  case subOnly(Int, actor: String?, timestamp: Double?)
  case poll(ChatPoll)
  case pollStop(ChatPoll.Result)
  case vote(option: Int?, quantity: Int)
  case voteCounted(Int)
  case whisperSent
  case reloadAssets(String?)
  case reload
  case other
}

enum ChatProtocol {
  static func decode(_ frame: String, depth: Int = 0) throws -> ChatEvent {
    guard depth < 4 else { return .other }
    let parts = frame.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
    let command = parts.first.map(String.init) ?? ""
    let body = parts.count > 1 ? String(parts[1]) : ""
    if command == "PING" { return .ping(body) }
    if command == "RELOAD" { return .reload }
    if command == "POLLSTOP", body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return .pollStop(ChatPoll.Result([:]))
    }
    if command == "REFRESHCHATASSETS" {
      let payload = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
      return .reloadAssets(payload?["cacheKey"] as? String ?? (payload?["cacheKey"] as? NSNumber)?.stringValue)
    }
    let value = try JSONSerialization.jsonObject(with: Data(body.utf8), options: .fragmentsAllowed)
    let payload = value as? [String: Any] ?? [:]
    switch command {
    case "ME":
      let user = ChatUser(payload)
      return .identity(user.nick.isEmpty ? nil : user)
    case "UPDATEUSER": return .updateUser(ChatUser(payload))
    case "MSG", "PRIVMSG", "BROADCAST", "SUBSCRIPTION", "GIFTSUB", "MASSGIFT", "DONATION",
      "XPOST", "SPOTLIGHT", "VESTABOARD_LEAD", "VESTABOARD_HOURLY", "VESTABOARD_RESET":
      return .message(ChatMessage(payload: payload, whisper: command == "PRIVMSG", kind: command))
    case "HISTORY":
      let frames = value as? [String] ?? []
      return .history(
        frames.compactMap { try? decode($0, depth: depth + 1) })
    case "PAIDEVENTS":
      return .paidEvents((value as? [String] ?? []).compactMap {
        if case .message(let message) = try? decode($0, depth: depth + 1) { return message }
        return nil
      })
    case "SPOTLIGHTS": return .spotlights((value as? [[String: Any]] ?? []).map { ChatMessage(payload: $0, kind: "SPOTLIGHT") })
    case "UNSPOTLIGHT": return .unspotlight(payload["key"] as? String ?? "")
    case "REMOVEEVENT": return .removeEvent(payload["data"] as? String ?? payload["uuid"] as? String ?? "")
    case "ERR": return .error(ChatServerError(value))
    case "BAN", "MUTE", "UNBAN", "UNMUTE", "DEATH":
      return .moderation(command: command, actor: payload["nick"] as? String ?? "System",
        target: payload[command == "DEATH" ? "nick" : "data"] as? String ?? "",
        duration: payload["duration"] as? Double ?? 0,
        timestamp: payload["timestamp"] as? Double ?? Date().timeIntervalSince1970 * 1000)
    case "PIN":
      return .pinned(
        (payload["data"] as? String ?? "").isEmpty ? nil : ChatMessage(payload: payload, kind: "PIN"))
    case "NAMES": return .names((payload["users"] as? [[String: Any]] ?? []).map(ChatUser.init))
    case "JOIN": return .presence(joined: [ChatUser(payload)], removed: [])
    case "QUIT": return .presence(joined: [], removed: [payload["nick"] as? String ?? ""])
    case "USERSDELTA": return .presence(joined: (payload["users"] as? [[String: Any]] ?? []).map(ChatUser.init),
      removed: (payload["removed"] as? [[String: Any]] ?? []).compactMap { $0["nick"] as? String })
    case "SUBONLY": return .subOnly(payload["data"] as? String == "on" ? max(1, payload["tier"] as? Int ?? 1) : 0,
      actor: payload["nick"] as? String, timestamp: payload["timestamp"] as? Double)
    case "POLLSTART": return ChatPoll(payload).map(ChatEvent.poll) ?? .other
    case "POLLSTOP": return .pollStop(ChatPoll.Result(payload))
    case "VOTECAST": return .vote(option: ChatPoll.counter(payload["vote"]), quantity: ChatPoll.counter(payload["quantity"]) ?? 0)
    case "VOTECOUNTED": return .voteCounted(ChatPoll.counter(payload["vote"]) ?? 0)
    case "PRIVMSGSENT": return .whisperSent
    default: return .other
    }
  }

  static func frame(_ command: String, _ payload: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
    return command + " " + String(decoding: data, as: UTF8.self)
  }

  static func encode(text: String, recipient: String? = nil) throws -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 500 else { throw ChatInputError.invalidLength }
    var payload = ["data": trimmed]
    if let recipient, !recipient.isEmpty { payload["nick"] = recipient }
    return try frame(recipient == nil ? "MSG" : "PRIVMSG", payload)
  }
}

enum ChatInputError: LocalizedError {
  case invalidLength, disconnected, loginRequired, invalidCommand(String)
  var errorDescription: String? {
    switch self {
    case .invalidLength: return "Messages must contain 1–500 characters."
    case .disconnected: return "Chat is disconnected. Wait for it to reconnect."
    case .loginRequired: return "Sign in to Destiny.gg in Account settings to send messages."
    case .invalidCommand(let usage): return usage
    }
  }
}

enum ChatPollInput {
  static func duration(_ input: String) throws -> Double {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800]
    let multiplier = input.last.flatMap { units[$0] } ?? 1
    let number = multiplier == 1 && input.last != "s" ? input : String(input.dropLast())
    guard let value = Double(number), value.isFinite, value > 0, value * multiplier <= 604800 else {
      throw ChatInputError.invalidCommand("Use a duration such as 30s, 5m, 1h, or 1d (up to 7 days).")
    }
    return value * multiplier
  }
  static func parse(_ input: String, weighted defaultWeighted: Bool) throws -> [String: Any] {
    var words = input.split(whereSeparator: { $0.isWhitespace })[...]
    var hidden = false, weighted = defaultWeighted
    while let word = words.first {
      let flag = word.lowercased()
      guard flag == "--hidden" || flag == "--weighted" else { break }
      if flag == "--hidden" { hidden = true } else { weighted = true }
      words = words.dropFirst()
    }

    var seconds = 30.0
    if let last = words.last?.lowercased(), let unit = last.last, unit == "s" || unit == "m",
      let value = Double(last.dropLast()), value.isFinite, value >= 0 {
      seconds = value * (unit == "m" ? 60 : 1)
      words = words.dropLast()
    }
    let text = words.joined(separator: " ")
    guard let separator = text.firstIndex(of: "?"), separator != text.startIndex else {
      throw ChatInputError.invalidCommand("Usage: /poll [--hidden] [--weighted] question? option or option [30s]")
    }
    let question = String(text[...separator])
    let answers = text[text.index(after: separator)...].trimmingCharacters(in: .whitespaces)
    let options = answers.isEmpty ? ["Yes", "No"] : answers.replacingOccurrences(of: "(?i)\\bor\\b", with: "\n", options: .regularExpression)
      .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    let needsMultiple = ["how", "why", "when", "what", "where"].contains(question.prefix(while: { $0.isLetter }).lowercased())
    guard question.count <= 500, options.count <= 100, !needsMultiple || options.count >= 2,
      options.allSatisfy({ !$0.isEmpty && $0.count <= 500 })
    else { throw ChatInputError.invalidCommand("Use a question and nonempty poll options separated by 'or'.") }
    return ["question": question, "options": options, "time": min(600, max(5, seconds)) * 1000, "weighted": weighted, "hidden": hidden]
  }
}

// IDs in a message window are unique. Only use a delta when a complete suffix
// survives in place; filters, newly combined rows and reorders can change the middle.
enum ChatOrderChange: Equatable {
  case unchanged
  case replace
  case slide(remove: [String], append: [String])

  static func between(_ old: [String], _ next: [String]) -> Self {
    guard let first = next.first else { return old.isEmpty ? .unchanged : .replace }
    guard let trim = old.firstIndex(of: first) else { return .replace }
    let kept = old.count - trim
    // If more IDs leave than stay, sending a snapshot is already cheaper.
    guard trim <= kept, kept <= next.count, old[trim...].elementsEqual(next.prefix(kept)) else { return .replace }
    if trim == 0 && kept == next.count { return .unchanged }
    let remove = Array(old.prefix(trim)), append = Array(next.dropFirst(kept))
    // A rotation must move an existing node, not discard it and expect a new record.
    if !remove.isEmpty && !append.isEmpty && !Set(remove).isDisjoint(with: append) { return .replace }
    return .slide(remove: remove, append: append)
  }
}

struct MessageBuffer: Sendable {
  private(set) var capacity: Int
  private(set) var messages: ArraySlice<ChatMessage> = []
  private var positions: [String: Int] = [:]
  private var lastByAuthor: [String: Int] = [:]
  private(set) var revision = 0

  init(capacity: Int = 1000) {
    self.capacity = max(1, capacity)
  }

  mutating func append(_ incoming: [ChatMessage]) {
    for message in incoming where positions[message.id] == nil {
      positions[message.id] = messages.endIndex
      lastByAuthor[message.nick.lowercased()] = messages.endIndex
      messages.append(message)
    }
    if messages.count > capacity {
      let count = messages.count - capacity
      for message in messages.prefix(count) { positions.removeValue(forKey: message.id) }
      messages.removeFirst(count)
      // Bound the backing storage retained by the slice.
      if messages.startIndex >= capacity { replace(with: Array(messages)) }
    }
  }

  func retained(_ id: String, before cursor: Int) -> Bool {
    guard let index = positions[id] else { return false }
    return index < cursor
  }
  func containsAuthor(_ id: String) -> Bool {
    guard let index = lastByAuthor[id] else { return false }
    return index >= messages.startIndex
  }
  mutating func resize(_ count: Int) {
    capacity = max(1, count)
    replace(with: Array(messages.suffix(capacity)))
  }
  mutating func replace(with rows: [ChatMessage]) {
    revision += 1
    messages = rows[...]
    positions.removeAll(keepingCapacity: true)
    lastByAuthor.removeAll(keepingCapacity: true)
    for (index, message) in rows.enumerated() {
      positions[message.id] = index
      lastByAuthor[message.nick.lowercased()] = index
    }
  }
  mutating func moderate(nick: String, timestamp: Double) {
    for index in messages.indices where messages[index].nick.caseInsensitiveCompare(nick) == .orderedSame
      && messages[index].timestamp <= timestamp && !messages[index].removed {
      messages[index].removed = true
      revision += 1
    }
  }
  mutating func removeWhispers() {
    replace(with: messages.filter { !$0.whisper })
  }
}
