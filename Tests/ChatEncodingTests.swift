import Foundation

enum ChatEncodingTests {
  static func run() throws {
    let cases: [(String, String?, String)] = [
      ("  Hello\n", nil, #"MSG {"data":"Hello"}"#),
      ("Hello", "EscapeAltDelete", #"PRIVMSG {"data":"Hello","nick":"EscapeAltDelete"}"#),
      ("Hello", "", #"PRIVMSG {"data":"Hello"}"#),
    ]
    for (text, recipient, expected) in cases {
      let encoded = try ChatProtocol.encode(text: text, recipient: recipient)
      precondition(encoded == expected, "Keep the existing chat wire format")
    }
    let text = "Hello \"world\"\n👋"
    let encoded = try ChatProtocol.encode(text: text)
    let payload = try JSONSerialization.jsonObject(with: Data(encoded.dropFirst(4).utf8)) as! [String: String]
    precondition(payload == ["data": text], "Keep escaping and Unicode content")
    _ = try ChatProtocol.encode(text: String(repeating: "👋", count: 500))
    for invalid in ["", " \n\t", String(repeating: "a", count: 501)] {
      do {
        _ = try ChatProtocol.encode(text: invalid)
        preconditionFailure("Invalid message lengths must remain rejected")
      } catch ChatInputError.invalidLength {}
    }
    print("Passed chat encoding, whisper recipient, Unicode, escaping, and length regressions")
    testChatOrder()
    testMessageWindow()
    testEmoteCombos()
    testComposer()
    testSentHistory()
    testWhisperUnread()
  }

  private static func testMessageWindow() {
    let rows = (0..<8).map { ChatMessage(payload: ["uuid": "id-\($0)", "nick": $0 == 0 ? "Bob" : "Alice", "data": "\($0)"], whisper: $0 == 3) }
    var window = MessageBuffer(capacity: 3)
    window.append([rows[0], rows[1], rows[1], rows[2]])
    let cursor = window.messages.endIndex
    window.append([rows[3]])
    precondition(!window.containsAuthor("bob") && window.containsAuthor("alice"))
    precondition(!window.retained(rows[0].id, before: cursor))
    precondition(window.retained(rows[1].id, before: cursor))
    precondition(Array(window.messages[cursor...]) == [rows[3]])
    window.append([rows[0]])
    precondition(window.containsAuthor("bob"))
    precondition(!window.retained(rows[0].id, before: cursor), "Reinserted IDs must get a new position")
    window.removeWhispers()
    precondition(Array(window.messages) == [rows[2], rows[0]])
    let revision = window.revision
    window.append(Array(rows[4...]))
    precondition(window.revision != revision && window.messages.elementsEqual(rows.suffix(3)))
    window.moderate(nick: "alice", timestamp: .greatestFiniteMagnitude)
    precondition(window.messages.allSatisfy(\.removed))
    window.resize(1)
    precondition(window.messages.count == 1 && window.messages.first?.id == rows.last?.id)
  }

  private static func testEmoteCombos() {
    func row(_ id: String, _ nick: String, _ text: String = "Wave", kind: String = "MSG", whisper: Bool = false) -> ChatMessage {
      ChatMessage(payload: ["uuid": id, "nick": nick, "data": text, "timestamp": 1_700_000_000_000],
        whisper: whisper, kind: kind)
    }
    func combine(_ rows: [ChatMessage]) -> [ChatMessage] {
      ChatMessage.combiningEmotes(rows) { word, user in
        ["Wave", "Hey"].contains(word) && user.nick != "Ineligible"
      }
    }
    let first = row("first", "Alice")
    let second = row("second", "Bob", "/ME  Wave ")
    let third = row("third", "Alice", "Wave")
    precondition(combine([first])[0].accessibilityLabel(title: "Alice", hidden: false) == "Alice: Wave")
    let pair = combine([first, second])
    precondition(pair.map(\.id) == [first.id], "The second consecutive emote promotes the first row")
    precondition(pair[0].comboNicks == ["Alice", "Bob"] && pair[0].timestamp == first.timestamp && pair[0].user == first.user)
    precondition(pair[0].accessibilityLabel(title: "Alice", hidden: false) == "2-message Wave combo")
    let triple = combine([first, second, third])[0]
    let extended = ChatMessage.combiningEmotes([third], after: pair[0]) { word, _ in word == "Wave" }
    precondition(extended == [triple], "An incoming batch must extend the previous combo")
    precondition(triple.comboNicks == ["Alice", "Bob", "Alice"], "Counts messages, not unique nicknames")
    precondition(triple.accessibilityLabel(title: "Alice", hidden: true) == "Alice: Message deleted. Tap to reveal.")

    var removed = row("removed", "Cai")
    removed.removed = true
    for interruption in [
      row("plain", "Cai", "some text"), row("other", "Cai", "Hey"), row("multi", "Cai", "Wave Wave"),
      row("case", "Cai", "wave"), row("dm", "Cai", whisper: true),
      row("announcement", "Cai", kind: "BROADCAST"), row("locked", "Ineligible"), removed,
    ] {
      let interrupted = combine([first, interruption, second])
      precondition(interrupted.map(\.id) == [first.id, interruption.id, second.id])
      precondition(interrupted.allSatisfy { $0.comboNicks.count <= 1 })
    }
    let disabled = ChatMessage.combiningEmotes([first, second]) { _, _ in false }
    precondition(disabled == [first, second], "Missing emote access preserves normal user rows")
    print("Passed emote promotion threshold, stable first row, author-free narration and combo boundaries")
  }

  private static func testWhisperUnread() {
    precondition(ChatWhisperUnread(counts: [Int]()).badge == nil)
    precondition(ChatWhisperUnread(-1).badge == nil)
    precondition(ChatWhisperUnread(counts: [2, 0, 7]).badge == "9")
    precondition(ChatWhisperUnread(99).badge == "99")
    let large = ChatWhisperUnread(counts: [99, 2])
    precondition(large.badge == "99+" && large.count == 101)
    precondition(ChatWhisperUnread(counts: [Int.max, -7, 2]).count == Int.max)
    print("Passed unread whisper totals and badge formatting")
  }

  private static func testSentHistory() {
    var history = ChatSentHistory()
    history.record("a whisper", recipient: "Bob")
    history.record("/w Bob a whisper", recipient: nil)
    precondition(history.messages.isEmpty && history.move(older: true, draft: "") == nil)
    for i in 1...21 { history.record("line \(i)", recipient: nil) }
    history.record("line 21", recipient: nil)
    precondition(history.messages.count == 20 && history.messages.first == "line 2")
    precondition(history.move(older: true, draft: "unfinished") == nil)
    precondition(history.move(older: true, draft: "") == "line 21")
    precondition(history.move(older: true, draft: "line 21") == "line 20")
    precondition(history.move(older: false, draft: "line 20") == "line 21")
    precondition(history.move(older: false, draft: "line 21") == "" && history.recalled == nil)
    _ = history.move(older: true, draft: "")
    precondition(history.move(older: false, draft: "edited") == nil && history.recalled == nil)
    print("Passed public sent-history limits, whisper exclusion, navigation and draft preservation")
  }

  private static func testComposer() {
    let viewer = ChatUser(["nick": "viewer"])
    let pollster = ChatUser(["nick": "pollster", "roles": ["POLLS"]])
    let host = ChatUser(["nick": "host", "roles": ["HOST"]])
    let mod = ChatUser(["nick": "mod", "roles": ["MODERATOR"]])
    let ordinary = ChatComposer.completions("/", account: viewer, whisper: false)
    precondition(ordinary.contains("/emotes") && ordinary.contains("/showpoll") && ordinary.contains("/w"))
    precondition(!ordinary.contains("/pin") && !ordinary.contains("/poll") && !ordinary.contains("/host"))
    precondition(ChatComposer.completions("/PO", account: pollster, whisper: false).contains("/poll"))
    precondition(ChatComposer.completions("/ho", account: host, whisper: false) == ["/host"])
    let moderator = ChatComposer.completions("/", account: mod, whisper: false)
    precondition(moderator.contains("/pin") && moderator.contains("/poll") && moderator.contains("/host"))
    precondition(Set(moderator).count == moderator.count)
    precondition(ChatComposer.completions("/", account: mod, whisper: true) == ["/exit", "/me"])
    precondition(ChatComposer.whisperAction(" /EXIT \n") == .exit)
    precondition(ChatComposer.whisperAction("/ignore user") == .rejectCommand)
    precondition(ChatComposer.whisperAction("/me waves") == .send)
    precondition(ChatComposer.whisperAction("hello /exit") == .send)
    precondition(!ChatComposer.confirmed([]) && !ChatComposer.confirmed(["no"]) && !ChatComposer.confirmed(["y", "no"]))
    precondition(ChatComposer.confirmed(["YES"]) && ChatComposer.confirmed(["y"]))
    let url = URL(string: "https://example.invalid/emote.png")!
    precondition(ChatComposer.emoteList(["B": url, "A": url]) == "Emotes: A, B.")
    precondition(ChatComposer.tagList(colors: ["bob": "red", "amy": "blue"], notes: ["bob": "note"])
      == "amy (blue)\nbob (red) note")
    print("Passed chat command roles, whisper handling, bulk confirmations and local list regressions")
  }

  private static func testChatOrder() {
    let ids = ["a", "b", "c"]
    precondition(ChatOrderChange.between([], []) == .unchanged)
    precondition(ChatOrderChange.between([], ids) == .replace)
    precondition(ChatOrderChange.between(ids, []) == .replace)
    precondition(ChatOrderChange.between(ids, ids) == .unchanged, "Combo-only updates keep the same IDs")
    precondition(ChatOrderChange.between(ids, ids + ["d"]) == .slide(remove: [], append: ["d"]))
    precondition(ChatOrderChange.between(ids, ["b", "c"]) == .slide(remove: ["a"], append: []))
    for replacement in [["x", "a", "b", "c"], ["a", "c"], ["a", "b"], ["b", "c", "a"], ["x", "y"]] {
      precondition(ChatOrderChange.between(ids, replacement) == .replace)
    }
    for count in [1_000, 5_000] {
      let old = (0..<count).map { String($0) }
      let incoming = (count..<(count + 10)).map { String($0) }
      let next = Array(old.dropFirst(10)) + incoming
      precondition(ChatOrderChange.between(old, next) == .slide(remove: Array(old.prefix(10)), append: incoming))
    }
    print("Passed chat window append, trim, combo, filter, reorder, and reset regressions")
  }
}
