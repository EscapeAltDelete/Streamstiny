import Foundation

struct ChatUser: Identifiable, Equatable, Sendable {
  let userID: Int?
  let nick: String
  let features: [String]
  let roles: [String]
  let bio: String?
  let created: String?
  let age: String?
  let gender: String?
  let watching: StreamSource?
  let watchingDisplayName: String?
  let patreonMember: Bool
  let tier: Int
  var id: String { nick.lowercased() }
  var moderator: Bool { roles.contains("ADMIN") || roles.contains("MODERATOR") }
  var canRemoveEvents: Bool { moderator || roles.contains("EVENTS") }
  var canPoll: Bool { moderator || roles.contains("POLLS") }
  var privileged: Bool { moderator || roles.contains("PROTECTED") }
  init(_ payload: [String: Any]) {
    userID = payload["id"] as? Int ?? payload["userId"] as? Int
    nick = payload["nick"] as? String ?? payload["username"] as? String ?? ""
    features = payload["features"] as? [String] ?? []
    roles = payload["roles"] as? [String] ?? []
    patreonMember = payload["patreonMember"] as? Bool ?? false
    tier = max(0, (payload["subscription"] as? [String: Any])?["tier"] as? Int ?? 0)
    bio = payload["bio"] as? String
    created = payload["createdDate"] as? String
    age = payload["age"] as? String
    gender = payload["gender"] as? String
    if let embed = payload["watching"] as? [String: Any], let platform = embed["platform"] as? String,
      let provider = StreamSource.Provider.platform(platform), let key = embed["id"] as? String,
      let source = try? StreamSource.parse(key, provider: provider) {
      watching = source
      let name = (embed["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      watchingDisplayName = name?.isEmpty == false ? name : nil
    } else {
      watching = nil
      watchingDisplayName = nil
    }
  }
}

struct ChatPoll: Equatable, Sendable {
  struct Result: Sendable {
    let totals: [Int]?
    let total: Int?
    init(_ payload: [String: Any]) {
      totals = (payload["totals"] as? [Int])?.map { max(0, $0) }
      total = ChatPoll.counter(payload["totalvotes"])
    }
  }

  let id: String
  let question: String
  let options: [String]
  let nick: String
  let weighted: Bool
  let hidden: Bool
  let duration: TimeInterval
  let ends: Date
  private(set) var totals: [Int]
  private(set) var total: Int
  private(set) var canVote: Bool
  private(set) var myVote: Int
  private(set) var ended = false
  private(set) var completed = false
  private var receivedResults = false

  var showsResults: Bool { !hidden || receivedResults }
  // The website ranks tied options by their original order.
  var winner: Int? {
    guard completed, showsResults, let best = totals.max(), best > 0 else { return nil }
    return totals.firstIndex(of: best)
  }

  init?(_ payload: [String: Any], received: Date = Date()) {
    guard let question = payload["question"] as? String,
      let options = payload["options"] as? [String], (1...100).contains(options.count),
      let start = Self.instant(payload["start"]),
      let milliseconds = payload["time"] as? Double, milliseconds.isFinite, (0...600_000).contains(milliseconds)
    else { return nil }
    let now = Self.instant(payload["now"]) ?? received
    self.question = question
    self.options = options
    nick = payload["nick"] as? String ?? ""
    weighted = payload["weighted"] as? Bool ?? false
    let hidden = payload["hidden"] as? Bool ?? false
    self.hidden = hidden
    duration = milliseconds / 1000
    id = "\(start.timeIntervalSince1970):\(nick):\(question)"
    // Use the server's elapsed time rather than the device's wall clock.
    ends = received.addingTimeInterval(max(0, min(duration, duration - now.timeIntervalSince(start))))
    let incoming = payload["totals"] as? [Int] ?? []
    let totals = options.indices.map { !hidden && $0 < incoming.count ? max(0, incoming[$0]) : 0 }
    self.totals = totals
    total = Self.counter(payload["totalvotes"]) ?? totals.reduce(0, Self.add)
    let choice = Self.counter(payload["myvote"]) ?? 0
    let myVote = (1...options.count).contains(choice) ? choice : 0
    self.myVote = myVote
    canVote = payload["canvote"] as? Bool == true && myVote == 0
  }

  func isOpen(at date: Date = Date()) -> Bool { !ended && ends > date }

  func choice(in text: String, at date: Date = Date()) -> Int? {
    guard isOpen(at: date), text.utf8.allSatisfy({ (48...57).contains($0) }),
      let option = Int(text), (1...options.count).contains(option)
    else { return nil }
    return option
  }

  func share(for index: Int) -> Double {
    guard showsResults, total > 0 else { return 0 }
    return min(1, Double(totals[index]) / Double(total))
  }

  mutating func recordVote(option: Int?, quantity: Int) {
    guard !completed, quantity > 0 else { return }
    // Hidden updates report participation without naming the selected option.
    if !hidden {
      guard let option, (1...options.count).contains(option) else { return }
      totals[option - 1] = Self.add(totals[option - 1], quantity)
    }
    total = Self.add(total, quantity)
  }

  mutating func recordMyVote(_ option: Int) -> Bool {
    guard myVote == 0, (1...options.count).contains(option) else { return false }
    myVote = option
    canVote = false
    return true
  }

  mutating func closeVoting() { ended = true; canVote = false }

  mutating func finish(_ result: Result) {
    closeVoting()
    completed = true
    if let final = result.totals, final.count == options.count {
      totals = final
      receivedResults = true
      total = result.total ?? final.reduce(0, Self.add)
    } else if let total = result.total {
      self.total = total
    }
  }

  static func counter(_ raw: Any?) -> Int? {
    guard let value = raw as? Int ?? (raw as? String).flatMap(Int.init), value >= 0 else { return nil }
    return value
  }

  private static func add(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? Int.max : sum
  }

  private static func instant(_ raw: Any?) -> Date? {
    if let milliseconds = raw as? Double, milliseconds.isFinite {
      return Date(timeIntervalSince1970: milliseconds / 1000)
    }
    guard let text = raw as? String else { return nil }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = parser.date(from: text) { return date }
    parser.formatOptions = [.withInternetDateTime]
    return parser.date(from: text)
  }
}

struct ChatServerError: Sendable {
  let code: String
  let muteSeconds: Double?
  let message: String
  init(_ value: Any) {
    let payload = value as? [String: Any] ?? [:]
    code = payload["description"] as? String ?? value as? String ?? "Chat request rejected"
    muteSeconds = payload["muteTimeLeft"] as? Double
    switch code {
    case "needlogin", "notloggedin": message = "Sign in to Destiny.gg in Account settings to send messages."
    case "invalidtoken": message = "Your Destiny.gg session was rejected. Sign in again."
    case "muted": message = "You are temporarily muted."
    case "banned": message = "You are banned from chat. Check your Destiny.gg profile."
    case "submode": message = "Chat is subscriber-only (Tier \(payload["tier"] as? Int ?? 1)+)."
    case "duplicate": message = "You already sent that message."
    case "throttled", "ratelimit": message = "You are sending messages too quickly. Wait and try again."
    case "nopermission": message = "Your account does not have permission for that action."
    case "notfound": message = "That user could not be found."
    case "bannedphrase": message = "Your message contains a blocked phrase: \(payload["filtered"] as? String ?? "")."
    case "toomanyconnections": message = "Too many chat connections. Close another session and try again."
    default: message = code
    }
  }
}
