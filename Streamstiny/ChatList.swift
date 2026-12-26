import SwiftUI
import WebKit

struct ChatList: UIViewRepresentable {
  let messages: [ChatMessage]
  var liveEnd: Int? = nil
  let emotes: EmoteStore
  let fontSize: Double
  let timestamps: Bool
  let onStream: (StreamSource) -> Void
  var chat: ChatStore? = nil
  var stateRevision = 0
  var backgroundColor: UIColor = .systemBackground
  var watchingFocus = false

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeUIView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
  func updateUIView(_ view: WKWebView, context: Context) {
    if view.scrollView.backgroundColor != backgroundColor { view.scrollView.backgroundColor = backgroundColor }
    context.coordinator.parent = self
    context.coordinator.refresh()
  }
  static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { coordinator.stop() }

  @MainActor final class Coordinator: ChatWebCoordinator {
    var parent: ChatList
    private var inputs: [String: Input] = [:]
    private var renderContext: RenderContext?
    private var ids: ArraySlice<String> = []
    private var cursor: Int?
    private var appearance: NSDictionary?
    private var updateRevision = 0
    private var revealed: Set<String> = []
    private weak var bottomButton: UIButton?
    private let formatter = DateFormatter()
    private static let tagColors = ["green":"#34c759", "yellow":"#ffcc00", "orange":"#ff9500", "red":"#ff3b30", "purple":"#af52de", "blue":"#007aff", "sky":"#32ade6", "lime":"#00c7be", "pink":"#ff2d55", "black":"CanvasText"]
    private struct RenderContext: Equatable {
      let options: String
      let revision: Int
      let chatRevision: Int?
      let chat: ObjectIdentifier?
      let watchingFocus: Bool
      let mentionNick: String?
      let highlightedAuthors: Set<String>
      let highlightWords: String
    }
    private struct Input: Equatable {
      let message: ChatMessage
      let user: ChatUser
      let tag: String?
      let tagColor: String?
      let highlighted: Bool
      let spotlightedBy: String?
      let faded: Bool
      let revealed: Bool
      let options: String
    }
    init(_ parent: ChatList) { self.parent = parent; super.init(emotes: parent.emotes) }
    override func makeWebView() -> WKWebView {
      let view = super.makeWebView()
      var configuration = UIButton.Configuration.filled()
      configuration.image = UIImage(systemName: "arrow.down")
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
      configuration.cornerStyle = .capsule
      let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
        self?.call("scrollToBottom", arguments: [:])
      })
      button.accessibilityLabel = "Scroll to bottom"
      button.accessibilityHint = "Return to the latest messages and follow live chat."
      button.accessibilityIdentifier = "chatScrollToBottom"
      button.isHidden = true; button.alpha = 0; button.isUserInteractionEnabled = false
      button.layer.shadowColor = UIColor.black.cgColor
      button.layer.shadowOpacity = 0.15; button.layer.shadowRadius = 4
      button.layer.shadowOffset = CGSize(width: 0, height: 2)
      button.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(button)
      NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 44),
        button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        button.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
      ])
      bottomButton = button
      return view
    }
    override func reset() {
      inputs.removeAll(); renderContext = nil; ids = []
      cursor = nil; appearance = nil
      bottomButton?.layer.removeAllAnimations()
      bottomButton?.alpha = 0; bottomButton?.isHidden = true; bottomButton?.isUserInteractionEnabled = false
    }
    override func updatePayload() -> [String: Any]? {
      let defaults = UserDefaults.standard
      let rules = ChatPreferences.textRules
      let format = defaults.string(forKey: "chatTimestampFormat") ?? "HH:mm"
      if formatter.dateFormat != format { formatter.dateFormat = format }
      let options = "\(emotes.catalogRevision):\(parent.timestamps):\(format):\(ChatPreferences.removedMessages):\(rules.configuration):\(defaults.bool(forKey: "previewChatImages")):\(defaults.bool(forKey: "highlightChatTags"))"
      let context = RenderContext(options: options, revision: parent.stateRevision,
        chatRevision: parent.chat?.renderingRevision(live: parent.liveEnd != nil), chat: parent.chat.map(ObjectIdentifier.init),
        watchingFocus: parent.watchingFocus,
        mentionNick: defaults.bool(forKey: "disableMentionHighlight") ? nil : parent.chat?.identity,
        highlightedAuthors: parent.chat?.highlighted ?? [], highlightWords: rules.configuration.highlights)
      let reuse = renderContext == context
      let reuseHighlights = renderContext?.mentionNick == context.mentionNick
        && renderContext?.highlightedAuthors == context.highlightedAuthors
        && renderContext?.highlightWords == context.highlightWords
      var updates: [[String: Any]] = []
      var payload = commonPayload(mode: "chat")
      payload["fontSize"] = UIFontMetrics.default.scaledValue(for: CGFloat(parent.fontSize))
      if let scroll = webView?.scrollView {
        payload["interacting"] = scroll.isTracking || scroll.isDragging || scroll.isDecelerating
      }
      let stylesheet = payload.removeValue(forKey: "stylesheet")
      let styleChanged = appearance?.isEqual(to: payload) != true
      if styleChanged { appearance = payload as NSDictionary }
      payload["stylesheet"] = stylesheet
      let rows = reconcile(incremental: reuse, payload: &payload)
      renderContext = context
      for message in rows {
        // Existing rows need no derived work until their content or context changes.
        let isRevealed = revealed.contains(message.id)
        let previous = inputs[message.id]
        let unchanged = previous?.message == message
        if reuse, unchanged, previous?.revealed == isRevealed { continue }
        let user = parent.chat?.users[message.nick.lowercased()] ?? message.user
        let highlighted: Bool
        if reuseHighlights, unchanged, let previous {
          highlighted = previous.highlighted
        } else {
          highlighted = ChatVisibility.highlightedAuthor(message, highlights: context.highlightedAuthors)
            || rules.highlighted(message.text)
            || context.mentionNick.map { ChatStore.mentions($0, in: message.text) } == true
        }
        let input = Input(message: message, user: user, tag: parent.chat?.tags[user.id], tagColor: parent.chat?.tagColors[user.id],
          highlighted: highlighted, spotlightedBy: parent.chat.flatMap {
            $0.spotlights.isEmpty ? nil : $0.spotlights[message.spotlightKey ?? message.spotlightIdentity]
          },
          faded: parent.watchingFocus && message.kind == "MSG" && !message.whisper && !highlighted && parent.chat?.isWatchingSame(message) != true,
          revealed: isRevealed, options: options)
        if previous != input {
          let record = render(input, rules: rules)
          inputs[message.id] = input; updates.append(record)
        }
      }
      guard !updates.isEmpty || payload["ids"] != nil || payload["delta"] != nil || styleChanged || stylesheet != nil else { return nil }
      updateRevision += 1
      payload["revision"] = updateRevision
      payload["records"] = updates
      return payload
    }
    private func reconcile(incremental: Bool, payload: inout [String: Any]) -> [ChatMessage] {
      let live = parent.liveEnd == nil || parent.chat?.activeRecipient != nil ? nil : parent.chat
      defer { cursor = live?.buffer.messages.endIndex }
      if incremental, let live, let cursor, cursor >= live.buffer.messages.startIndex {
        guard cursor != live.buffer.messages.endIndex else { return [] }
        let removed = Array(ids.prefix { !live.buffer.retained($0, before: cursor) })
        // Evicting a combo's anchor can promote one of its hidden participants.
        let lostCombo = removed.contains { (inputs[$0]?.message.comboNicks.count ?? 0) > 1 }
        if !lostCombo && (ids.isEmpty || removed.count < ids.count) {
          let tail = ids.last.flatMap { inputs[$0]?.message }
          let rows = emotes.combining(live.visibleMessages(from: cursor), after: tail)
          let appended = rows.dropFirst(rows.first?.id == tail?.id ? 1 : 0).map(\.id)
          if !appended.contains(where: { inputs[$0] != nil }) {
            if ids.isEmpty && !appended.isEmpty {
              payload["ids"] = appended
              ids = appended[...]
            } else if !removed.isEmpty || !appended.isEmpty {
              slide(remove: removed, append: appended, payload: &payload)
              ids.removeFirst(removed.count)
              ids.append(contentsOf: appended)
            }
            return rows
          }
        }
      }
      let rows = live.map { emotes.combining($0.visibleMessages(from: $0.buffer.messages.startIndex)) } ?? parent.messages
      let next = rows.map(\.id)
      let order: ChatOrderChange = renderContext == nil ? .replace : .between(Array(ids), next)
      switch order {
      case .unchanged: break
      case .replace:
        let retained = Set(next)
        revealed.formIntersection(retained)
        for id in ids where !retained.contains(id) { inputs.removeValue(forKey: id) }
        payload["ids"] = next
      case .slide(let remove, let append):
        slide(remove: remove, append: append, payload: &payload)
      }
      ids = next[...]
      return rows
    }
    private func slide(remove: [String], append: [String], payload: inout [String: Any]) {
      for id in remove { inputs.removeValue(forKey: id); revealed.remove(id) }
      payload["delta"] = ["count": ids.count, "tail": ids.last ?? "", "remove": remove, "append": append] as [String: Any]
    }
    private func render(_ input: Input, rules: ChatTextRules) -> [String: Any] {
      let message = input.message, user = input.user
      let hidden = message.removed && ChatPreferences.removedMessages == 1 && !input.revealed
      let actionBody = hidden ? nil : message.actionBody
      var body = hidden ? "[message deleted · tap to reveal]" : rules.censored(actionBody.map(String.init) ?? message.text)
      let sensitive = rules.sensitive(message.text)
      if sensitive {
        for match in ChatLinks.matches(in: body).reversed() {
          if let range = Range(match.range, in: body) { body.replaceSubrange(range, with: "[link hidden]") }
        }
      }
      var html = ""
      html += "<time class=\"time\" data-unixtimestamp=\"" + String(format: "%.0f", message.timestamp) + "\"" + (parent.timestamps ? "" : " hidden") + ">"
        + ChatHTML.escape(formatter.string(from: Date(timeIntervalSince1970: message.timestamp / 1000))) + "</time> "
      if ["SYSTEM", "COMMAND", "ERROR", "BROADCAST"].contains(message.kind) {
        let type = message.kind == "SYSTEM" ? "info" : message.kind.lowercased()
        html += "<span class=\"text\">" + ChatHTML.body(body, links: !sensitive) { emotes.catalog[$0] } + "</span>"
        return ["id": message.id, "html": html, "classes": "msg-chat msg-\(type)", "username": "",
          "accessibility": "\(message.heading ?? "Chat"): \(body)"]
      }
      var attribution = ""
      if let name = input.spotlightedBy, !name.isEmpty {
        attribution = "spotlighted by \(name)"
        html += "<span class=\"time spotlight-attribution\">" + ChatHTML.escape(attribution) + "</span> "
      }
      html += "<span class=\"byline\">"
      let badges = user.features.compactMap { name in emotes.flairs.first { $0.name == name } }
      html += "<span class=\"features\">" + badges.map(ChatHTML.flair).joined() + "</span> "
      let tagColor = input.tagColor.flatMap { Self.tagColors[$0] }
      let title = message.heading ?? message.nick
      html += ChatHTML.username(title, features: user.features, prioritizedFlairs: emotes.flairs, tagColor: tagColor)
        + "<span class=\"ctrl\">" + (actionBody != nil ? " " : message.whisper ? " whispered: " : ": ") + "</span>"
      if let tag = input.tag, !tag.isEmpty { html += "<span class=\"tag\">[" + ChatHTML.escape(tag) + "]</span>" }
      let reveal = message.removed && ChatPreferences.removedMessages == 1
      html += "</span><span class=\"text\(reveal ? " reveal" : "")\">" + ChatHTML.body(body, links: !hidden && !sensitive, isUser: { name in
        !hidden && self.parent.chat?.users[name.lowercased()] != nil
      }) { word in
        emotes.canUse(word, user: user) && !hidden ? emotes.catalog[word] : nil
      } + "</span>"
      if sensitive && !hidden { html += " <span class=\"time\">[sensitive links hidden]</span>" }
      if !hidden, !sensitive, UserDefaults.standard.bool(forKey: "previewChatImages"),
        let url = ChatLinks.matches(in: message.text).first(where: { ["png", "jpg", "jpeg", "gif", "webp"].contains($0.url.pathExtension.lowercased()) })?.url,
        let proxy = ChatAssetConfiguration.proxied(url) {
        html += "<img class=\"preview not-visible\" width=\"200\" height=\"120\" alt=\"Image preview\" data-resource=\"" + ChatHTML.escape(proxy.absoluteString) + "\">"
      }
      let combo = message.comboNicks.count
      let group = [50, 30, 20, 10, 5, 2].first { combo >= $0 } ?? 2
      let classes = "msg-chat " + (combo > 1 ? "msg-emote" : "msg-user") + (message.kind == "PIN" ? " msg-pinned" : "") + (combo <= 1 && actionBody != nil ? " action msg-me" : "") + (message.whisper ? " msg-whisper" : "") + (message.removed ? " removed" : "") + (body.hasPrefix(">") ? " green" : "") + " " + user.features.map(ChatHTML.escape).joined(separator: " ")
      let background = message.kind == "PIN" ? "transparent"
        : UserDefaults.standard.bool(forKey: "highlightChatTags") && tagColor != nil ? "color-mix(in srgb," + tagColor! + " 12%,transparent)"
        : input.highlighted ? "rgba(255,204,0,.12)" : input.spotlightedBy != nil ? "rgba(255,149,0,.15)" : message.heading != nil ? "rgba(128,128,128,.1)" : ""
      let label = message.accessibilityLabel(title: title, hidden: hidden)
      return ["id": message.id, "html": html, "classes": classes, "username": user.id, "faded": input.faded,
        "background": background, "combo": combo, "comboGroup": "x\(group)", "accessibility": attribution.isEmpty ? label : "\(label), \(attribution)"]
    }
    override func handle(_ request: [String: Any]) {
      if request["action"] as? String == "resync" {
        // Rebuild every record, even if the native inputs haven't changed.
        inputs.removeAll(); renderContext = nil; refresh()
        return
      }
      if request["action"] as? String == "following", let following = request["value"] as? Bool, let button = bottomButton {
        let show = !following
        guard button.isUserInteractionEnabled != show else { return }
        button.isUserInteractionEnabled = show
        if show { button.isHidden = false }
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
          delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
          button.alpha = show ? 1 : 0
        } completion: { _ in if button.alpha == 0 { button.isHidden = true } }
        return
      }
      if request["action"] as? String == "link", let address = request["url"] as? String,
        let url = URL(string: address), ["https", "http"].contains(url.scheme) { open(url) }
      guard let id = request["id"] as? String, let message = inputs[id]?.message else { return }
      if request["action"] as? String == "profile", let chat = parent.chat {
        if let nick = request["mention"] as? String, !nick.isEmpty {
          chat.requestedProfile = chat.users[nick.lowercased()] ?? ChatUser(["nick": nick])
        } else if !message.user.nick.isEmpty {
          chat.requestedProfile = chat.users[message.user.id] ?? message.user
        }
      }
      if request["action"] as? String == "reveal", message.removed, ChatPreferences.removedMessages == 1 {
        if !revealed.insert(id).inserted { revealed.remove(id) }
        cursor = nil
        refresh()
      }
    }
    private func open(_ url: URL) {
      if let source = ChatLinks.stream(at: url) { parent.onStream(source) } else { UIApplication.shared.open(url) }
    }
  }
}
