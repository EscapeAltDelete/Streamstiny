import Foundation
import Observation

enum ChatUserRosterTests {
  private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    var occurred: Bool { lock.withLock { changed } }
    func record() { lock.withLock { changed = true } }
  }

  @MainActor static func run() async throws {
    let stream = StreamSource(provider: .youtube, key: "jG6DCSZQydU")
    var watching: [String: Any] = ["platform": "youtube", "id": stream.key]
    let markup = "<img src=x> & **co**"
    let names: [(Any?, String?)] = [
      (nil, nil), (NSNull(), nil), ("  ", nil), (42, nil), ("Destiny", "Destiny"), (markup, markup),
    ]
    for (name, expected) in names {
      watching["displayName"] = name
      let viewer = ChatUser(["nick": "Viewer", "watching": watching])
      precondition(viewer.watching == stream && stream.matches(viewer.watching))
      precondition(viewer.watchingDisplayName == expected)
    }
    let invalid = ChatUser(["watching": ["platform": "youtube", "displayName": "Destiny"]])
    precondition(invalid.watching == nil && invalid.watchingDisplayName == nil)

    let host = ChatUser(["nick": "zMod", "roles": ["ADMIN"], "subscription": ["tier": 5]])
    let sub = ChatUser(["nick": "TheViewer", "subscription": ["tier": 3]])
    let unicode = ChatUser(["nick": "Änn"])
    let users = [unicode.id: unicode, sub.id: sub, host.id: host]
    let roster = ChatUserRoster()
    roster.replace(with: users)
    roster.update(host, id: host.id)
    precondition(roster.snapshot.rows.isEmpty, "Do not build the roster while closed")

    func matches(_ search: String) -> [ChatUser] {
      users.values.filter { search.isEmpty || $0.nick.localizedCaseInsensitiveContains(search) }.sorted { $0.id < $1.id }
    }
    roster.show(users, search: "")
    precondition(roster.snapshot.rows.map(\.nick) == matches("").map(\.nick))
    precondition(roster.snapshot.rows.first(where: { $0.id == host.id })?.status == .moderator)
    precondition(roster.snapshot.rows.first(where: { $0.id == sub.id })?.status == .subscriber(3))
    precondition(roster.snapshot.rows.first(where: { $0.id == unicode.id })?.status == .regular)
    for query in ["VIEW", "ÄN", "ä", "ann", "not present", "", " "] {
      roster.filter(query)
      precondition(roster.snapshot.count == users.count, "The header still shows the full count")
      precondition(roster.snapshot.rows.map(\.nick) == matches(query).map(\.nick))
    }
    roster.filter("ViEw")
    let noise = Changes()
    withObservationTracking { _ = roster.snapshot } onChange: { noise.record() }
    // A user appearing in chat with different badge/bio/watching information
    // doesn't change their name or reported role in the user list.
    for index in 0..<100 {
      let refreshed = ChatUser(["nick": sub.nick, "subscription": ["tier": 3],
        "bio": "Status \(index)", "watching": ["platform": "twitch", "id": "test\(index)"]])
      roster.update(refreshed, id: sub.id)
      roster.filter("ViEw")
    }
    try await Task.sleep(for: .milliseconds(150))
    precondition(!noise.occurred, "Do not invalidate rows for unshown metadata or unchanged searches")

    let promoted = ChatUser(["nick": "TheViewer", "roles": ["MODERATOR"], "subscription": ["tier": 3]])
    let joined = ChatUser(["nick": "AViewer"])
    roster.update(promoted, id: promoted.id)
    roster.update(joined, id: joined.id)
    roster.remove(host.id)
    precondition(!noise.occurred && roster.snapshot.rows.count == 1, "Batch presence and role changes")
    for _ in 0..<400 {
      if noise.occurred { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    precondition(noise.occurred && roster.snapshot.count == 3)
    precondition(roster.snapshot.rows.map(\.id) == [joined.id, promoted.id])
    precondition(roster.snapshot.rows.last?.status == .moderator, "Show new roles without resetting search")

    roster.replace(with: [:])
    roster.hide()
    precondition(roster.snapshot.rows.isEmpty && roster.snapshot.count == 0)
    roster.show(users, search: "zmod")
    try await Task.sleep(for: .milliseconds(150))
    precondition(roster.snapshot.rows.map(\.nick) == [host.nick], "A canceled publication cannot replace a reopened snapshot")
    roster.replace(with: [:])
    for _ in 0..<400 {
      if roster.snapshot.count == 0 { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    precondition(roster.snapshot.count == 0 && roster.snapshot.rows.isEmpty, "Reconnect replaces the old roster")
    roster.hide()
    print("Passed roster sorting, locale-aware filtering, roles, coalescing, reconnect and observation regressions")
  }
}
