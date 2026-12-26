import SwiftUI
import UserNotifications
@preconcurrency import KSPlayer

@main struct StreamstinyApp: App {
  private let notificationDelegate = ChatNotificationDelegate()
  init() {
    HLSLowLatency.migratePreference()
    KSOptions.logLevel = .panic
    KSOptions.logger = SilentPlaybackLog()
    UNUserNotificationCenter.current().delegate = notificationDelegate
  }
  var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
  @State private var chat = ChatStore()
  @State private var library = StreamLibrary()
  @State private var emotes = EmoteStore()
  @State private var draft = ""
  @State private var chatTools = false
  @State private var emotePicker = false
  @State private var whispers = false
  @State private var settings = false
  @State private var sources = false
  @State private var controls = PlaybackControls()
  @State private var playback = NativePlayback()
  @State private var showChat = false
  @State private var sending = false
  @State private var mounted = false
  @AppStorage("chatOnLeft") private var chatOnLeft = false
  @AppStorage("chatOverlay") private var chatOverlay = false
  @AppStorage("chatFraction") private var chatFraction = 0.36
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @AppStorage("fontSize") private var fontSize = 15.0
  @AppStorage("timestamps") private var timestamps = false

  var body: some View {
    GeometryReader { geometry in
      let landscape =
        verticalSizeClass == .compact
        || (horizontalSizeClass == .regular && geometry.size.width > geometry.size.height)
      let chatVisible = !landscape || showChat
      let overlay = landscape && chatOverlay
      let layout =
        overlay
        ? AnyLayout(ZStackLayout(alignment: landscape ? (chatOnLeft ? .leading : .trailing) : .bottom))
        : landscape ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
      let chatExtent = ChatSize.extent(
        size: geometry.size,
        fraction: chatFraction, landscape: landscape)
      layout {
        if landscape && chatVisible && !overlay && chatOnLeft {
          chatPanel.frame(width: chatExtent).frame(maxHeight: .infinity)
        }
        PlayerView(
          source: library.selected, blocked: library.banned[library.selected.id],
          chatGesturesEnabled: landscape, playback: playback, controls: controls, library: library,
          gesturesBlocked: settings || sources || chatTools || emotePicker || whispers || chat.requestedProfile != nil || chat.error != nil,
          addStream: { sources = true }
        ) { showChat.toggle() }
        .frame(
          width: landscape && chatVisible && !overlay ? geometry.size.width - chatExtent : nil,
          height: !landscape && chatVisible && !overlay
            ? geometry.size.height - chatExtent : nil
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        if chatVisible && !(landscape && !overlay && chatOnLeft) {
          chatPanel
            .frame(width: landscape ? chatExtent : nil, height: landscape ? nil : chatExtent)
            .frame(maxWidth: landscape ? nil : .infinity, maxHeight: landscape ? .infinity : nil)
        }
      }
    }
    .sheet(isPresented: $settings) { SettingsView(chat: chat).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
    .sheet(isPresented: $sources) { AddStreamView(library: library).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
    .sheet(isPresented: $chatTools) { ChatToolsView(emotes: emotes, chat: chat).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
    .sheet(isPresented: $whispers) { ChatWhisperInbox(chat: chat).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
    .sheet(item: $chat.requestedProfile) { user in ChatUserProfileView(emotes: emotes, initial: user, chat: chat).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
    .sheet(isPresented: $emotePicker) {
      ChatEmotePicker(emotes: emotes, account: chat.account) { name in draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + name + " " }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
    .alert(
      "Chat",
      isPresented: Binding(get: { chat.error != nil }, set: { if !$0 { chat.error = nil } })
    ) {
      Button("OK") { chat.error = nil }
    } message: {
      Text(chat.error ?? "")
    }
    .task {
      mounted = true
      emotes.resume()
      chat.start()
      chat.selectedSource = library.selected
      library.start()
      await emotes.load()
    }
    .onDisappear {
      mounted = false
      emotes.releaseMemory(suspend: true)
      Task {
        guard !mounted else { return }
        async let chatStop: Void = chat.stop()
        async let directoryStop: Void = library.stop()
        _ = await (chatStop, directoryStop)
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        emotes.releaseMemory(suspend: true)
        Task {
          guard scenePhase == .background else { return }
          async let chatStop: Void = chat.stop()
          async let directoryStop: Void = library.stop()
          _ = await (chatStop, directoryStop)
        }
      } else if phase == .active {
        emotes.resume()
        chat.start()
        library.start()
        Task { await emotes.load() }
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
    ) { _ in
      emotes.releaseMemory()
    }
    .onChange(of: chat.assetRevision) { _, _ in Task { await emotes.load(force: true, cacheKey: chat.assetCacheKey) } }
    .onChange(of: chat.connected) { _, connected in
      if connected {
        emotes.recoverAssets()
        Task { await emotes.load(force: emotes.status != nil) }
      }
    }
    .onChange(of: chat.settingsRevision) { _, _ in emotes.refreshPreferences() }
    .onChange(of: library.selected) { _, source in chat.selectedSource = source }
    .onChange(of: chat.requestedSource) { _, source in
      if let source { library.select(source); chat.requestedSource = nil }
    }
    .onChange(of: chat.requestedReply) { _, nick in
      if let nick { chat.activeRecipient = nil; draft = nick + " "; chat.requestedReply = nil }
    }
    .onChange(of: draft) { _, text in
      if let recalled = chat.sentHistory.recalled, text != recalled { chat.sentHistory.endRecall() }
    }
    .onChange(of: chat.activeRecipient) { _, _ in
      if chat.sentHistory.recalled == draft { draft = "" }
      chat.sentHistory.endRecall()
    }
    .onChange(of: chat.identity) { _, _ in
      if chat.sentHistory.recalled == draft { draft = "" }
      chat.sentHistory = ChatSentHistory()
    }
    .background(.black)
    .statusBarHidden(true)
    .persistentSystemOverlays(controls.visible ? .visible : .hidden)
  }

  private var chatPanel: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Button { chatTools = true } label: {
          Label("Chat tools", systemImage: "person.2")
        }.labelStyle(.iconOnly).accessibilityLabel("Users, whispers, and search")
        if chat.subOnly > 0 { Text("Tier \(chat.subOnly)+").font(.caption2) }
        if let pinned = chat.pinned, chat.dismissedPin == pinned.id {
          Button { chat.dismissedPin = nil } label: { Image(systemName: "pin") }.accessibilityLabel("Show pinned message")
        }
        ChatPollRevealButton(chat: chat)
        Spacer()
        Button {
          settings = true
        } label: {
          Image(systemName: "gearshape")
        }
        .frame(width: 36, height: 32)
        .accessibilityLabel("Chat settings")
      }.font(ChatComposerToolbar.iconFont).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 8)
      if let pinned = chat.pinned, chat.dismissedPin != pinned.id {
        ChatPinView(message: pinned, chat: chat, emotes: emotes, fontSize: fontSize,
          onStream: { library.select($0) })
      }
      ChatPollView(chat: chat)
      if !chat.paidEvents.isEmpty {
        ChatEventBar(chat: chat, emotes: emotes, fontSize: fontSize, onStream: { library.select($0) })
      }
      ChatList(
        messages: chat.activeRecipient == nil ? [] : emotes.combining(chat.visibleMessages(from: 0)),
        liveEnd: chat.activeRecipient == nil ? chat.buffer.messages.endIndex : nil, emotes: emotes,
        fontSize: fontSize, timestamps: timestamps,
        onStream: { library.select($0) }, chat: chat,
        stateRevision: chat.renderingRevision(live: chat.activeRecipient == nil) ^ emotes.revision, watchingFocus: chat.watchingFocus
      )
      .accessibilityIdentifier("chat")
      if let status = emotes.status {
        Text(status).font(.caption2).foregroundStyle(.secondary).padding(4)
      }
      if let recipient = chat.activeRecipient {
        HStack {
          Text("Whisper to \(recipient)").font(.caption)
          if DestinyAccount.hasSession {
            Button("Earlier") { Task { await chat.loadConversation(recipient, older: true) } }.font(.caption)
          }
          Spacer()
          Button("Back to chat") { chat.activeRecipient = nil }
        }.padding(.horizontal)
      }
      HStack(alignment: .bottom) {
        TextField(
          chat.identity != nil ? "Message chat" : "Sign in through Account settings", text: $draft,
          axis: .vertical
        ).lineLimit(1...4).textFieldStyle(.roundedBorder).frame(minHeight: 44).onSubmit { send() }
        Button(action: send) {
          Image(systemName: "arrow.up.circle.fill").font(.title)
            .frame(width: ChatComposerToolbar.buttonSize, height: ChatComposerToolbar.buttonSize)
            .contentShape(Rectangle())
        }
          .disabled(
            sending || (!chat.canSend && !draft.hasPrefix("/"))
              || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ).accessibilityLabel("Send message")
      }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 2)
      composerToolbar
    }.background(Color(.systemBackground))
  }

  private var composerToolbar: some View {
    let emoteButton = Button { emotePicker = true } label: { ChatComposerToolbar.glyph("face.smiling") }
      .buttonStyle(.plain).accessibilityLabel("Choose emote").accessibilityIdentifier("chatEmotes")
    let actions = ChatComposerToolbar(chat: chat, openWhispers: { whispers = true })
    return ViewThatFits(in: .horizontal) {
      HStack(spacing: 4) {
        emoteButton
        composerExtras
        Spacer(minLength: 0)
        actions
      }
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 0) {
          emoteButton
          // Keep the Whispers button below Send even if the remaining width
          // requires scrolling to reach the other tools.
          ScrollView(.horizontal, showsIndicators: false) { actions }
            .defaultScrollAnchor(.trailing)
            .frame(maxWidth: ChatComposerToolbar.actionsWidth)
            .frame(height: ChatComposerToolbar.buttonSize)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        composerExtras
      }
    }.font(ChatComposerToolbar.iconFont).foregroundStyle(.secondary)
      .padding(.horizontal, 12).padding(.bottom, 6)
  }

  private var composerExtras: some View {
    HStack(spacing: 6) {
      if chat.activeRecipient == nil, !sending, !chat.sentHistory.messages.isEmpty,
        draft.isEmpty || chat.sentHistory.recalled == draft {
        Button { recall(older: true) } label: { Image(systemName: "clock.arrow.circlepath") }
          .accessibilityLabel("Recall previous message").keyboardShortcut(.upArrow, modifiers: .control)
        if chat.sentHistory.recalled != nil {
          Button { recall(older: false) } label: { Image(systemName: "arrow.down") }
            .accessibilityLabel("Recall next message or clear").keyboardShortcut(.downArrow, modifiers: .control)
        }
      }
      if UserDefaults.standard.object(forKey: "chatAutocomplete") as? Bool ?? true {
        ChatCompletionBar(draft: $draft, users: chat.users, emotes: emotes, account: chat.account,
          whisper: chat.activeRecipient != nil, ignored: chat.ignored)
      }
    }
  }

  private func recall(older: Bool) {
    if let text = chat.sentHistory.move(older: older, draft: draft) { draft = text }
  }

  private func send() {
    guard !sending else { return }
    let text = draft
    let target = chat.activeRecipient
    if target != nil {
      switch ChatComposer.whisperAction(text) {
      case .exit: chat.activeRecipient = nil; draft = ""; return
      case .rejectCommand: chat.error = "Use /exit to return to public chat before running commands."; return
      case .send: break
      }
    }
    sending = true
    Task {
      if await chat.send(text, recipient: target, emoteCatalog: emotes.catalog), draft == text { draft = "" }
      sending = false
    }
  }
}

struct AddStreamView: View {
  let library: StreamLibrary
  @State private var input = ""
  @State private var error: String?
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        Section("Stream URL") {
          TextField("Paste a stream URL", text: $input).keyboardType(.URL)
            .textInputAutocapitalization(
              .never
            ).autocorrectionDisabled()
          Button {
            do {
              library.select(try StreamSource.parse(input))
              dismiss()
            } catch { self.error = error.localizedDescription }
          } label: { Label("Watch stream", systemImage: "play.fill") }
          .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
      }.navigationTitle("Add stream").navigationBarTitleDisplayMode(.inline).toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
  }
}
