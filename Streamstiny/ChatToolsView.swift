import SwiftUI

struct ChatPollRevealButton: View {
  let chat: ChatStore
  var body: some View {
    if !chat.pollVisible, chat.poll != nil {
      Button { chat.showPoll() } label: { Image(systemName: "chart.bar") }.accessibilityLabel("Show poll")
    }
  }
}

struct ChatPollView: View {
  let chat: ChatStore
  var body: some View {
    // Observe vote updates here, not in the parent that renders the chat history.
    if chat.pollVisible, let poll = chat.poll {
      ChatPollCard(chat: chat, poll: poll).id(poll.id)
    }
  }
}

private struct ChatPollCard: View {
  let chat: ChatStore
  let poll: ChatPoll
  @AppStorage("collapseChatPolls") private var collapsePolls = false
  @State private var readerExpansion: Bool?
  @ScaledMetric(relativeTo: .caption) private var optionsHeight: CGFloat = 155
  private var expanded: Bool { readerExpansion ?? (!collapsePolls && poll.options.count <= 3) }
  private var status: String {
    if poll.ended { return poll.showsResults ? "Results" : "Voting closed" }
    if poll.hidden { return poll.weighted ? "Hidden subscriber-weighted poll" : "Hidden poll" }
    return poll.weighted ? "Subscriber-weighted poll" : "Live poll"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button { readerExpansion = !expanded } label: {
          VStack(alignment: .leading, spacing: 2) {
            Label(poll.question, systemImage: "chart.bar").font(.caption.weight(.semibold)).lineLimit(2)
            Text("\(status) · \(poll.total) \(poll.total == 1 ? "vote" : "votes")").font(.caption2)
          }.frame(maxWidth: .infinity, alignment: .leading)
          Image(systemName: expanded ? "chevron.up" : "chevron.down")
        }.buttonStyle(.plain)
          .accessibilityHint(expanded ? "Hide options" : "Show options")
        Button { chat.pollVisible = false } label: { Image(systemName: "xmark") }
          .accessibilityLabel("Hide poll")
      }
      if !poll.ended, poll.duration > 0 {
        let interval = poll.ends.addingTimeInterval(-poll.duration)...poll.ends
        HStack {
          if !poll.nick.isEmpty { Text("Started by \(poll.nick)").lineLimit(1) }
          Spacer()
          Text(timerInterval: interval, countsDown: true, showsHours: false).monospacedDigit()
        }.font(.caption2).foregroundStyle(.secondary)
        ProgressView(timerInterval: interval, countsDown: true) { EmptyView() } currentValueLabel: { EmptyView() }
          .progressViewStyle(.linear).accessibilityHidden(true)
      }
      if expanded {
        if poll.hidden && !poll.showsResults {
          Text(poll.completed ? "Results unavailable." : "Results stay hidden until the server closes voting.")
            .font(.caption2).foregroundStyle(.secondary)
        }
        ScrollViewReader { scroll in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
              ForEach(poll.options.indices, id: \.self) { index in
                option(index).id(index)
              }
            }
          }.frame(maxHeight: optionsHeight)
            .onChange(of: poll.winner, initial: true) { _, winner in
              if let winner { scroll.scrollTo(winner, anchor: .center) }
            }
        }
        if chat.account?.canPoll == true, chat.connected, !poll.ended {
          Button("Stop poll", role: .destructive) { Task { _ = await chat.send("/pollstop") } }.font(.caption)
        }
      } else if let winner = poll.winner {
        Label("\(winner + 1). \(poll.options[winner]) won", systemImage: "trophy")
          .font(.caption).lineLimit(2)
      }
    }.padding(8).background(.tint.opacity(0.08))
  }

  private func option(_ index: Int) -> some View {
    let choice = index + 1
    let selected = poll.myVote == choice
    let winner = poll.winner == index
    let percentage = Int((poll.share(for: index) * 100).rounded())
    return Button { Task { _ = await chat.vote(choice) } } label: {
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text("\(choice).").monospacedDigit().foregroundStyle(.secondary)
          Text(verbatim: poll.options[index])
          if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
          if winner { Image(systemName: "trophy.fill").foregroundStyle(Color.green).accessibilityHidden(true) }
          Spacer(minLength: 4)
          if poll.showsResults {
            Text("\(percentage)% (\(poll.totals[index]))").monospacedDigit()
          } else {
            Text("?").foregroundStyle(.secondary)
          }
        }
        if poll.showsResults {
          ProgressView(value: poll.share(for: index)).tint(winner ? Color.green : .accentColor)
            .accessibilityHidden(true)
        }
      }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .disabled(!chat.canVote(in: poll))
      .accessibilityLabel("\(choice). \(poll.options[index])")
      .accessibilityValue((poll.showsResults ? "\(percentage) percent, \(poll.totals[index]) votes" : "Results hidden")
        + (selected ? ", your vote" : "") + (winner ? ", winner" : ""))
  }
}

struct ChatPinView: View {
  let message: ChatMessage
  let chat: ChatStore
  let emotes: EmoteStore
  let fontSize: Double
  let onStream: (StreamSource) -> Void
  @State private var expanded = false
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button { expanded.toggle() } label: {
          Label(expanded ? "Pinned message" : "\(message.nick): \(message.text)", systemImage: "pin.fill")
            .font(.caption).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
          Image(systemName: expanded ? "chevron.up" : "chevron.down")
        }.buttonStyle(.plain).accessibilityLabel(expanded ? "Collapse pin" : "Expand pin")
        Button { chat.dismissPinned() } label: { Image(systemName: "xmark") }.accessibilityLabel("Dismiss pin")
      }.padding(8)
      if expanded {
        ChatList(messages: [message], emotes: emotes, fontSize: fontSize, timestamps: true,
          onReply: { chat.requestedReply = $0 }, onWhisper: { chat.openConversation($0) },
          onIgnore: { chat.ignore($0) }, onStream: onStream, chat: chat, stateRevision: chat.renderingRevision ^ emotes.revision, backgroundColor: .clear)
          .frame(height: 150)
        if chat.account?.moderator == true {
          Button("Unpin", role: .destructive) { Task { _ = await chat.send("/unpin") } }.font(.caption).padding(4)
        }
      }
    }.background(.quaternary).onChange(of: message.id) { _, _ in expanded = false }
  }
}

struct ChatToolsView: View {
  let emotes: EmoteStore
  @Bindable var chat: ChatStore
  @Environment(\.dismiss) private var dismiss
  @AppStorage("focusChatMentions") private var focusMentions = false
  @State private var search = ""
  @State private var profile: ChatUser?
  var body: some View {
    NavigationStack {
      List {
        Section("Messages") {
          TextField("Search chat", text: $chat.filter)
          Toggle("Only messages mentioning me", isOn: $focusMentions)
          Toggle("Fade messages watching other streams", isOn: $chat.watchingFocus)
          Toggle("Hide messages watching other streams", isOn: $chat.hideUnfocused)
          if chat.hideUnfocused && chat.watchingFocus { Text("Hiding is paused while fade focus is on.").font(.caption).foregroundStyle(.secondary) }
          Button("Clear search") { chat.filter = ""; focusMentions = false }
        }
        if let identity = chat.identity {
          Section("Account") {
            Text(identity)
            if chat.banned { Text("Banned from chat").foregroundStyle(.red) }
            if let until = chat.mutedUntil, until > Date() {
              HStack { Text("Muted for"); Text(until, style: .timer) }
            }
            Link("Profile and ban information", destination: URL(string: "https://www.destiny.gg/profile")!)
          }
        }
        Section("Whispers") {
          ForEach(chat.conversationNames.keys.sorted(), id: \.self) { nick in
            Button {
              chat.openConversation(nick); dismiss()
            } label: {
              HStack {
                VStack(alignment: .leading) {
                  Text(chat.conversationNames[nick] ?? nick)
                  if let preview = chat.conversationPreviews[nick] { Text(preview).font(.caption).lineLimit(1).foregroundStyle(.secondary) }
                }
                Spacer()
                if let count = chat.unreadWhispers[nick], count > 0 { Text("\(count)").monospacedDigit() }
              }
            }
          }
          if chat.conversationNames.isEmpty { Text("Long press a message to start a whisper.").foregroundStyle(.secondary) }
          if chat.loadingConversations { ProgressView("Loading conversations…") }
          if chat.moreConversations { Button("More conversations") { Task { await chat.loadConversations(more: true) } } }
          Button("Return to public chat") { chat.activeRecipient = nil; dismiss() }
        }
        Section("Users (\(chat.users.count))") {
          TextField("Find user", text: $search).textInputAutocapitalization(.never).autocorrectionDisabled()
          ForEach(chat.users.values.filter { search.isEmpty || $0.nick.localizedCaseInsensitiveContains(search) }.sorted { $0.id < $1.id }) { user in
            Menu {
              Button { profile = user } label: { Label("Profile and badges", systemImage: "person.crop.circle") }
              Button { chat.openConversation(user.nick); dismiss() } label: { Label("Whisper", systemImage: "envelope") }
              Button(chat.ignored.contains(user.id) ? "Unignore" : "Ignore") {
                if chat.ignored.contains(user.id) { chat.unignore(user.nick) } else { chat.ignore(user.nick) }
              }
              Button(chat.highlighted.contains(user.id) ? "Remove highlight" : "Highlight") {
                chat.highlight(user.nick, enabled: !chat.highlighted.contains(user.id))
              }
            } label: {
              HStack {
                Text(user.nick)
                Spacer()
                Text(user.moderator ? "Moderator" : user.tier > 0 ? "Tier \(user.tier)" : "")
                  .font(.caption).foregroundStyle(.secondary)
              }.foregroundStyle(.primary)
            }
          }
        }
        Section("Ignored users") {
          ForEach(chat.ignored.sorted(), id: \.self) { nick in
            HStack { Text(nick); Spacer(); Button("Unignore") { chat.unignore(nick) } }
          }
        }
        Section { Text(ChatStore.commandHelp).font(.caption).textSelection(.enabled) }
      }.listStyle(.insetGrouped).navigationTitle("Chat tools").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(item: $profile) { user in ChatUserProfileView(emotes: emotes, initial: user, chat: chat) }
        .task { await chat.loadConversations() }
    }
  }
}

struct ChatEmotePicker: View {
  let emotes: EmoteStore
  let account: ChatUser?
  let insert: (String) -> Void
  @State private var search = ""
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if let status = emotes.status { Text(status).font(.caption).foregroundStyle(.secondary).padding(8) }
        ChatAssetView(emotes: emotes, mode: "picker", account: account, search: search,
          onInsert: { name in insert(name); dismiss() }, favorites: emotes.favorites, revision: emotes.revision)
      }
        .searchable(text: $search).navigationTitle("Emotes").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
    .task { await emotes.load() }
  }
}

struct ChatCompletionBar: View {
  @Binding var draft: String
  let users: [String: ChatUser]
  let emotes: EmoteStore
  let account: ChatUser?
  let whisper: Bool
  let ignored: Set<String>
  private var token: String { draft.last?.isWhitespace == true ? "" : String(draft.split(whereSeparator: { $0.isWhitespace }).last ?? "") }
  private var suggestions: [String] {
    let token = self.token
    if token.hasPrefix("/") {
      guard draft.trimmingCharacters(in: .whitespacesAndNewlines) == token else { return [] }
      return ChatComposer.completions(token, account: account, whisper: whisper)
    }
    guard token.count >= 2 else { return [] }
    let mention = token.hasPrefix("@")
    let needle = (mention ? String(token.dropFirst()) : token).lowercased()
    let names = users.compactMap { key, user in
      key.hasPrefix(needle) && !ignored.contains(key) ? (mention ? "@" : "") + user.nick : nil
    }
    if mention { return Array(names.sorted().prefix(8)) }
    let matches = emotes.catalog.keys.filter { $0.lowercased().hasPrefix(needle) && emotes.canUse($0, user: account) }
    return Array(Set(names + matches).sorted().prefix(8))
  }
  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack {
        ForEach(suggestions.prefix(8), id: \.self) { suggestion in
          Button(suggestion) { draft = String(draft.dropLast(token.count)) + suggestion + " " }
            .font(.caption).buttonStyle(.bordered)
        }
      }
    }
  }
}
