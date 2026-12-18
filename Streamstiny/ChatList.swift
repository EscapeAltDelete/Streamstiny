import SwiftUI
import WebKit

struct ChatList: UIViewRepresentable {
  let messages: [ChatMessage]
  var liveEnd: Int? = nil
  let emotes: EmoteStore
  let fontSize: Double
  let timestamps: Bool
  let onReply: (String) -> Void
  let onWhisper: (String) -> Void
  let onIgnore: (String) -> Void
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
    private var sending = false
    private var pending = false
    private var revealed: Set<String> = []
    private weak var bottomButton: UIButton?
    private let formatter = DateFormatter()
    private static let tagColors = ["green":"#34c759", "yellow":"#ffcc00", "orange":"#ff9500", "red":"#ff3b30", "purple":"#af52de", "blue":"#007aff", "sky":"#32ade6", "lime":"#00c7be", "pink":"#ff2d55", "black":"CanvasText"]
    private let announcement = UIImage(systemName: "megaphone.fill")?.withTintColor(.systemBlue, renderingMode: .alwaysOriginal).pngData()?.base64EncodedString()
    private struct RenderContext: Equatable {
      let options: String
      let revision: Int
      let chatRevision: Int?
      let chat: ObjectIdentifier?
      let watchingFocus: Bool
      let mentionHighlight: Bool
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
      inputs.removeAll(); renderContext = nil; ids = []; sending = false; pending = false
      cursor = nil; appearance = nil
      bottomButton?.layer.removeAllAnimations()
      bottomButton?.alpha = 0; bottomButton?.isHidden = true; bottomButton?.isUserInteractionEnabled = false
    }
    override func refresh() {
      guard ready else { return }
      if sending { pending = true; return }
      let defaults = UserDefaults.standard
      let rules = ChatPreferences.textRules
      let format = defaults.string(forKey: "chatTimestampFormat") ?? "HH:mm"
      if formatter.dateFormat != format { formatter.dateFormat = format }
      let options = "\(emotes.catalogRevision):\(parent.timestamps):\(format):\(ChatPreferences.removedMessages):\(rules.configuration):\(defaults.bool(forKey: "previewChatImages")):\(defaults.bool(forKey: "highlightChatTags"))"
      let context = RenderContext(options: options, revision: parent.stateRevision,
        chatRevision: parent.chat?.renderingRevision(live: parent.liveEnd != nil), chat: parent.chat.map(ObjectIdentifier.init),
        watchingFocus: parent.watchingFocus, mentionHighlight: !defaults.bool(forKey: "disableMentionHighlight"))
      let reuse = renderContext == context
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
        if reuse, let previous = inputs[message.id], previous.message == message, previous.revealed == isRevealed { continue }
        let user = parent.chat?.users[message.nick.lowercased()] ?? message.user
        let highlighted = parent.chat?.isHighlighted(message, rules: rules) ?? rules.highlighted(message.text)
        let input = Input(message: message, user: user, tag: parent.chat?.tags[user.id], tagColor: parent.chat?.tagColors[user.id],
          highlighted: highlighted, spotlightedBy: parent.chat.flatMap {
            $0.spotlights.isEmpty ? nil : $0.spotlights[message.spotlightKey ?? message.spotlightIdentity]
          },
          faded: parent.watchingFocus && message.kind == "MSG" && !message.whisper && !highlighted && parent.chat?.isWatchingSame(message) != true,
          revealed: isRevealed, options: options)
        if inputs[message.id] != input {
          let record = render(input, rules: rules)
          inputs[message.id] = input; updates.append(record)
        }
      }
      guard !updates.isEmpty || payload["ids"] != nil || payload["delta"] != nil || styleChanged || stylesheet != nil else { return }
      updateRevision += 1
      payload["revision"] = updateRevision
      payload["records"] = updates
      sending = true
      call("update", arguments: ["payload": payload]) { [weak self] in
        guard let self else { return }
        sending = false
        if pending { pending = false; refresh() }
      }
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
      var body = hidden ? "[message deleted · long press to reveal]" : rules.censored(actionBody.map(String.init) ?? message.text)
      let sensitive = rules.sensitive(message.text)
      if sensitive {
        for match in ChatLinks.matches(in: body).reversed() {
          if let range = Range(match.range, in: body) { body.replaceSubrange(range, with: "[link hidden]") }
        }
      }
      var html = ""
      html += "<time class=\"time\" data-unixtimestamp=\"" + String(format: "%.0f", message.timestamp) + "\"" + (parent.timestamps ? "" : " hidden") + ">"
        + ChatHTML.escape(formatter.string(from: Date(timeIntervalSince1970: message.timestamp / 1000))) + "</time> "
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
      if message.kind == "BROADCAST", message.heading == "Announcement", let announcement {
        html += "<img class=\"announcement\" alt=\"\" src=\"data:image/png;base64," + announcement + "\"> "
      }
      html += ChatHTML.username(title, features: user.features, prioritizedFlairs: emotes.flairs, tagColor: tagColor)
        + "<span class=\"ctrl\">" + (actionBody != nil ? " " : message.whisper ? " whispered: " : ": ") + "</span>"
      if let tag = input.tag, !tag.isEmpty { html += "<span class=\"tag\">[" + ChatHTML.escape(tag) + "]</span>" }
      html += "</span><span class=\"text\">" + ChatHTML.body(body, links: !hidden && !sensitive) { word in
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
      let classes = "msg-chat " + (combo > 1 ? "msg-emote" : "msg-user") + (combo <= 1 && actionBody != nil ? " action msg-me" : "") + (message.whisper ? " msg-whisper" : "") + (message.removed ? " removed" : "") + (body.hasPrefix(">") ? " green" : "") + " " + user.features.map(ChatHTML.escape).joined(separator: " ")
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
      if request["action"] as? String == "profile", let id = request["id"] as? String,
        let message = inputs[id]?.message { parent.chat?.requestedProfile = parent.chat?.users[message.nick.lowercased()] ?? message.user }
    }
    override func actions(_ request: [String: Any]) -> [UIMenuElement] {
      guard let id = request["id"] as? String, let message = inputs[id]?.message else { return [] }
      return actions(message)
    }
    private func open(_ url: URL) {
      if let source = ChatLinks.stream(at: url) { parent.onStream(source) } else { UIApplication.shared.open(url) }
    }
    private func actions(_ message: ChatMessage) -> [UIMenuElement] {
      // Row actions still use the real first message, not every participant.
      let firstAuthor = message.comboNicks.count > 1 ? message.nick : nil
      var actions: [UIMenuElement] = [
        UIAction(title: firstAuthor.map { "Reply to \($0)" } ?? "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) {
          [weak self] _ in
          self?.parent.onReply(message.nick)
        },
        UIAction(title: firstAuthor.map { "Whisper to \($0)" } ?? "Whisper", image: UIImage(systemName: "envelope")) { [weak self] _ in
          self?.parent.onWhisper(message.nick)
        },
        UIAction(title: firstAuthor == nil ? "Copy" : "Copy first message", image: UIImage(systemName: "doc.on.doc")) { _ in
          UIPasteboard.general.string = message.text
        },
        UIAction(title: firstAuthor.map { "Ignore \($0)" } ?? "Ignore user", image: UIImage(systemName: "person.slash")) {
          [weak self] _ in
          self?.parent.onIgnore(message.nick)
        },
      ]
      if message.removed {
        actions.insert(UIAction(title: revealed.contains(message.id) ? "Hide deleted text" : "Reveal deleted text", image: UIImage(systemName: "eye")) { [weak self] _ in
          guard let self else { return }
          if revealed.contains(message.id) { revealed.remove(message.id) } else { revealed.insert(message.id) }
          cursor = nil
          refresh()
        }, at: 0)
      }
      if let chat = parent.chat {
        actions.append(UIAction(title: firstAuthor.map { "Profile and badges for \($0)" } ?? "Profile and badges",
          image: UIImage(systemName: "person.crop.circle")) { _ in
          chat.requestedProfile = chat.users[message.nick.lowercased()] ?? message.user
        })
        let highlighted = chat.highlighted.contains(message.nick.lowercased())
        let highlightTitle = firstAuthor.map { highlighted ? "Remove highlight for \($0)" : "Highlight \($0)" }
          ?? (highlighted ? "Remove highlight" : "Highlight user")
        actions.append(UIAction(title: highlightTitle,
          image: UIImage(systemName: "highlighter")) { _ in
          chat.highlight(message.nick, enabled: !chat.highlighted.contains(message.nick.lowercased()))
        })
        // Private messages and local command results must never be published through moderator actions.
        if chat.account?.moderator == true, message.kind == "MSG", !message.whisper {
          let key = message.spotlightIdentity
          let spotlighted = chat.spotlights[key] != nil
          let spotlightTitle = spotlighted ? "Remove spotlight" : "Spotlight message"
          actions.append(UIAction(title: firstAuthor.map { spotlightTitle + " (\($0))" } ?? spotlightTitle,
            image: UIImage(systemName: "sparkles")) { _ in
            Task {
              do {
                try await chat.transmit(spotlighted ? "UNSPOTLIGHT" : "SPOTLIGHT", spotlighted
                  ? ["data": key] : ["nick": message.nick, "messageTimestamp": message.timestamp, "data": message.text])
              } catch { chat.error = error.localizedDescription }
            }
          })
          actions.append(UIAction(title: firstAuthor.map { "Pin first message (\($0))" } ?? "Pin message",
            image: UIImage(systemName: "pin")) { _ in
            Task { _ = await chat.send("/pin " + message.text) }
          })
          actions.append(UIAction(title: firstAuthor.map { "Mute \($0) for 10 minutes" } ?? "Mute for 10 minutes",
            image: UIImage(systemName: "speaker.slash")) { _ in
            Task { _ = await chat.send("/mute " + message.nick + " 10m") }
          })
        }
      }
      let links = ChatPreferences.sensitive(message.text) ? [] : ChatLinks.matches(in: message.text)
      if !links.isEmpty {
        for match in links {
          if let source = try? StreamSource.parse(match.url.absoluteString), source.provider != .direct {
            actions.append(UIAction(title: "Watch in Streamstiny", image: UIImage(systemName: "play.rectangle")) { [weak self] _ in self?.parent.onStream(source) })
          }
        }
      }
      actions += links.map { match in
        UIAction(
          title: "Open \(ChatLinks.stream(at: match.url)?.title ?? match.url.host ?? "link")",
          image: UIImage(systemName: "link")
        ) { [weak self] _ in self?.open(match.url) }
      }
      return actions
    }
  }
}
