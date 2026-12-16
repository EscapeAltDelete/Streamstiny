import SwiftUI

struct ChatWhisperInbox: View {
  let chat: ChatStore
  @Environment(\.dismiss) private var dismiss
  @State private var search = ""

  var body: some View {
    NavigationStack {
      List { ChatWhisperConversationSection(chat: chat, query: search) }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Find a conversation")
        .navigationTitle("Whispers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .task { await chat.loadConversations() }
    }
  }
}

struct ChatWhisperConversationSection: View {
  let chat: ChatStore
  var title: String? = nil
  var query = ""
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let names = chat.conversationNames.keys.filter { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }.sorted()
    Section {
      ForEach(names, id: \.self) { nick in
        let unread = ChatWhisperUnread(chat.unreadWhispers[nick] ?? 0)
        Button {
          chat.openConversation(chat.conversationNames[nick] ?? nick)
          dismiss()
        } label: {
          HStack(spacing: 10) {
            Circle()
              .fill(unread.count > 0 ? Color.accentColor : Color(.systemGray4))
              .frame(width: 6, height: 6)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
              Text(chat.conversationNames[nick] ?? nick)
                .fontWeight(unread.count > 0 ? .semibold : .regular)
                .foregroundStyle(.primary)
              if let preview = chat.conversationPreviews[nick], !preview.isEmpty {
                Text(preview).font(.caption).lineLimit(1).foregroundStyle(.secondary)
              }
            }
            Spacer(minLength: 4)
            if let badge = unread.badge {
              Text(badge).font(.caption.monospacedDigit()).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            }
          }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(unread.count > 0 ? "\(unread.count) unread" : "Read")
      }
      if names.isEmpty && !chat.loadingConversations {
        if !chat.hasSession {
          Text("Sign in to Destiny.gg in Account settings to see your whispers.").foregroundStyle(.secondary)
        } else if term.isEmpty {
          Text("Long press a chat message to start a whisper.").foregroundStyle(.secondary)
        } else {
          Text("No matching conversations loaded.").foregroundStyle(.secondary)
        }
      }
      if chat.loadingConversations { ProgressView("Loading conversations…") }
      if chat.moreConversations && !chat.loadingConversations {
        Button("More conversations") { Task { await chat.loadConversations(more: true) } }
      }
      if chat.activeRecipient != nil {
        Button("Return to public chat") { chat.activeRecipient = nil; dismiss() }
      }
    } header: {
      if let title { Text(title) }
    }
  }
}
