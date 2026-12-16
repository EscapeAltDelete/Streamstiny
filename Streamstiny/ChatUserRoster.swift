import Foundation
import Observation

// A small presentation index, active only while the user list is open.
@MainActor @Observable final class ChatUserRoster {
  struct Row: Identifiable, Equatable {
    enum Status: Equatable { case regular, moderator, subscriber(Int) }
    let id: String
    let nick: String
    let status: Status

    init(id: String, user: ChatUser) {
      self.id = id
      nick = user.nick
      status = user.moderator ? .moderator : user.tier > 0 ? .subscriber(user.tier) : .regular
    }
  }

  struct Snapshot: Equatable {
    var count = 0
    var rows: [Row] = []
  }

  private(set) var snapshot = Snapshot()
  @ObservationIgnored private var current: [String: Row]?
  @ObservationIgnored private var sorted: [Row] = []
  @ObservationIgnored private var search = ""
  @ObservationIgnored private var publication: Task<Void, Never>?

  deinit { publication?.cancel() }

  func show(_ users: [String: ChatUser], search: String) {
    guard current == nil else { return }
    current = Self.index(users)
    self.search = search
    publish()
  }

  func hide() {
    publication?.cancel(); publication = nil
    current = nil; sorted = []; search = ""
    if snapshot.count != 0 { snapshot = Snapshot() }
  }

  func replace(with users: [String: ChatUser]) {
    guard current != nil else { return }
    let next = Self.index(users)
    guard current != next else { return }
    current = next
    schedule()
  }

  func update(_ user: ChatUser, id: String) {
    guard current != nil else { return }
    let row = Row(id: id, user: user)
    guard current?[id] != row else { return }
    current?[id] = row
    schedule()
  }

  func remove(_ id: String) {
    if current?.removeValue(forKey: id) != nil { schedule() }
  }

  func filter(_ query: String) {
    guard search != query else { return }
    search = query
    publishFilter()
  }

  private static func index(_ users: [String: ChatUser]) -> [String: Row] {
    Dictionary(uniqueKeysWithValues: users.map { key, user in (key, Row(id: key, user: user)) })
  }

  // Related presence frames can arrive in bursts. Do not rebuild on every
  // event, or when only unshown attributes (such as watching) changed.
  private func schedule() {
    guard publication == nil else { return }
    publication = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(125)) } catch { return }
      guard let self else { return }
      publication = nil
      publish()
    }
  }

  private func publish() {
    guard let current else { return }
    sorted = current.values.sorted { $0.id < $1.id }
    publishFilter()
  }

  private func publishFilter() {
    let rows = search.isEmpty ? sorted : sorted.filter { $0.nick.localizedCaseInsensitiveContains(search) }
    let next = Snapshot(count: sorted.count, rows: rows)
    if snapshot != next { snapshot = next }
  }
}
