import Foundation

// ChatAssetLoader coalesces consumers before adding work. Delayed retries occupy
// queue entries rather than download slots or one sleeping task per image.
struct AssetDownloadQueue {
  typealias Instant = ContinuousClock.Instant
  let limit: Int
  private(set) var active: Set<URL> = []
  private(set) var nextWake: Instant?
  private var pending: [(url: URL, notBefore: Instant?)] = []
  private var throttled: [String: Instant] = [:]

  init(limit: Int = 4) { self.limit = max(1, limit) }

  mutating func enqueue(_ url: URL, notBefore: Instant? = nil) {
    pending.append((url, notBefore))
  }
  mutating func remove(_ url: URL) {
    if active.remove(url) == nil { pending.removeAll { $0.url == url } }
  }
  mutating func throttle(_ url: URL, until deadline: Instant) {
    guard let host = url.host?.lowercased() else { return }
    throttled[host] = max(deadline, throttled[host] ?? deadline)
  }

  // FIFO among eligible requests. With all slots busy, completion will drain
  // the queue, so no timer is necessary even if a backoff expires first.
  mutating func ready(at now: Instant) -> [URL] {
    nextWake = nil
    let available = limit - active.count
    guard available > 0 else { return [] }
    if !throttled.isEmpty { throttled = throttled.filter { $0.value > now } }
    var positions: [Int] = []
    for (index, entry) in pending.enumerated() {
      let hostLimit = throttled.isEmpty ? nil : throttled[entry.url.host?.lowercased() ?? ""]
      let deadline = max(entry.notBefore ?? now, hostLimit ?? now)
      if deadline > now {
        nextWake = min(nextWake ?? deadline, deadline)
        continue
      }
      positions.append(index)
      if positions.count == available { nextWake = nil; break }
    }
    let ready = positions.map { pending[$0].url }
    for index in positions.reversed() { pending.remove(at: index) }
    active.formUnion(ready)
    return ready
  }
}
