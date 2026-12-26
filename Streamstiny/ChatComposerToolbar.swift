import SwiftUI

struct ChatComposerToolbar: View {
  static let iconFont = Font.subheadline
  static let buttonSize: CGFloat = 44
  static let actionsWidth = buttonSize * 3
  let chat: ChatStore
  let openWhispers: () -> Void

  var body: some View {
    let unread = ChatWhisperUnread(counts: chat.unreadWhispers.values)
    HStack(spacing: 0) {
      Button { chat.watchingFocus.toggle() } label: {
        Self.glyph(chat.watchingFocus ? "eye.fill" : "eye", active: chat.watchingFocus)
      }
      .accessibilityIdentifier("focusSameStreamMessages")
      .accessibilityLabel("Focus viewers watching the same stream")
      .accessibilityValue(chat.watchingFocus ? "On" : "Off")
      .help("Highlight messages from viewers watching the same stream.")
      Button { chat.hideUnfocused.toggle() } label: {
        Self.glyph(chat.hideUnfocused ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle",
          active: chat.hideUnfocused)
      }
      .accessibilityIdentifier("hideUnfocusedMessages")
      .accessibilityLabel("Hide messages from other streams")
      .accessibilityValue(chat.hideUnfocused ? (chat.watchingFocus ? "Paused while focus is on" : "On") : "Off")
      .help("Hide messages from users not watching this stream; keep highlighted messages. Paused while fade focus is on.")
      Button(action: openWhispers) {
        Self.glyph(unread.count > 0 ? "envelope.fill" : "envelope", active: unread.count > 0)
          .overlay(alignment: .topTrailing) {
            if let badge = unread.badge {
              Text(badge)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 4)
                .foregroundStyle(Color(.systemBackground))
                .background(Color.accentColor, in: Capsule())
                .padding(.top, 1)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
          }
      }
      .accessibilityIdentifier("chatWhispers")
      .accessibilityLabel("Whispers")
      .accessibilityValue(unread.count > 0 ? "\(unread.count) unread" : "No unread messages")
    }
    .buttonStyle(.plain)
    .fixedSize(horizontal: true, vertical: false)
  }

  static func glyph(_ symbol: String, active: Bool = false) -> some View {
    Image(systemName: symbol)
      .font(iconFont)
      .foregroundStyle(active ? Color.accentColor : Color.secondary)
      .frame(width: buttonSize, height: buttonSize)
      .contentShape(Rectangle())
  }
}
