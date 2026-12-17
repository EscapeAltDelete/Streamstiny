import SwiftUI
import UserNotifications

struct SettingsView: View {
  let chat: ChatStore
  @Environment(\.dismiss) private var dismiss
  private enum Page: Hashable { case general, player, chat, notifications, accounts }

  var body: some View {
    NavigationStack {
      List {
        NavigationLink(value: Page.general) { Label("General", systemImage: "gearshape") }
        NavigationLink(value: Page.player) { Label("Player", systemImage: "play.circle") }
        NavigationLink(value: Page.chat) { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
        NavigationLink(value: Page.notifications) { Label("Notifications", systemImage: "bell") }
        NavigationLink(value: Page.accounts) { Label("Accounts", systemImage: "person.crop.circle") }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      // Only construct the selected form and start observing its preferences.
      .navigationDestination(for: Page.self) { page in
        switch page {
        case .general: GeneralPreferencesView()
        case .player: PlaybackPreferencesView()
        case .chat: ChatPreferencesView(chat: chat)
        case .notifications: NotificationPreferencesView(chat: chat)
        case .accounts: AccountPreferencesView(chat: chat)
        }
      }
    }
  }
}

struct PlaybackPreferencesView: View {
  @AppStorage("automaticCatchUp") private var automaticCatchUp = false
  @AppStorage("targetBuffer") private var targetBuffer = 3.0
  @AppStorage("highestQuality") private var highestQuality = false
  @AppStorage("twitchLowLatency") private var twitchLowLatency = false
  @AppStorage("kickLowLatency") private var kickLowLatency = false
  @AppStorage("youtubeLowLatency") private var youtubeLowLatency = false
  @AppStorage("angelthumpLowLatency") private var angelthumpLowLatency = false
  @AppStorage("linkersLowLatency") private var linkersLowLatency = false
  @AppStorage("twitchAdBlocking") private var twitchAdBlocking = false
  @AppStorage("showViewers") private var showViewers = false
  @AppStorage("showDGGViewers") private var showDGGViewers = false
  @AppStorage("showBitrate") private var showBitrate = false
  @AppStorage("enableStreamPinning") private var enablePinning = true
  var body: some View {
    Form {
      Section {
        Toggle("Automatic catch-up", isOn: $automaticCatchUp)
        Stepper(value: $targetBuffer, in: 0...20, step: 1) {
          LabeledContent("Target buffer", value: "\(Int(targetBuffer)) s")
        }.disabled(!automaticCatchUp)
      } header: { Text("Live buffer") } footer: {
        Text("Speeds up to 2× when the live buffer is above your target, then returns to normal.")
      }
      Section("Streams") {
        Toggle("Enable Stream Pinning", isOn: $enablePinning)
      }
      Section("Quality") {
        Toggle("Start at highest quality", isOn: $highestQuality)
      }
      Section {
        Toggle("Low latency", isOn: $twitchLowLatency)
        Toggle("Block Twitch ads", isOn: $twitchAdBlocking)
      } header: { Text("Twitch") } footer: {
        Text("Low latency downloads video segments before they finish and may buffer more on slower connections. Ad blocking uses a clean alternative stream when available and waits instead of playing detected ads when none is available. Quality may temporarily decrease during ads and returns when the selected stream is clean. Applies when opening or reloading a stream.")
      }
      Section {
        Toggle("Low latency", isOn: $kickLowLatency)
      } header: { Text("Kick") } footer: {
        Text("Downloads advertised video segments before they finish. May buffer more on slower connections.")
      }
      Section {
        Toggle("Low latency", isOn: $youtubeLowLatency)
      } header: { Text("YouTube") } footer: {
        Text("Experimental. Starts at the newest available live segment and may buffer more. YouTube's broadcast latency still applies.")
      }
      Section {
        Toggle("Low latency", isOn: $angelthumpLowLatency)
      } header: { Text("AngelThump") } footer: {
        Text("Starts closer to the live edge using completed segments. This is not early-segment streaming and may buffer more on slower connections.")
      }
      Section {
        Toggle("Low latency", isOn: $linkersLowLatency)
      } header: { Text("Linkers") } footer: {
        Text("Starts closer to the live edge using completed segments. This is not early-segment streaming and may buffer more on slower connections.")
      }
      Section("Stream information") {
        Toggle("Show Bitrate", isOn: $showBitrate)
        Toggle("Show DGG viewers", isOn: $showDGGViewers)
        Toggle("Show overall stream viewers", isOn: $showViewers)
      }
    }.navigationTitle("Player").navigationBarTitleDisplayMode(.inline)
  }
}

struct GeneralPreferencesView: View {
  @AppStorage("chatOnLeft") private var chatOnLeft = false
  @AppStorage("chatOverlay") private var chatOverlay = false
  @AppStorage("chatFraction") private var chatFraction = 0.36
  @AppStorage(PlaybackTapTiming.preferenceKey) private var tapDelayMS = PlaybackTapTiming.defaultDelayMS

  private var tapDelay: Binding<Double> {
    Binding(get: { Double(PlaybackTapTiming.normalized(tapDelayMS)) }, set: {
      tapDelayMS = PlaybackTapTiming.normalized(Int($0.rounded()))
    })
  }

  var body: some View {
    Form {
      Section("Landscape layout") {
        Picker("Chat position", selection: $chatOnLeft) {
          Text("Left").tag(true)
          Text("Right").tag(false)
        }
        Toggle("Overlay chat", isOn: $chatOverlay).accessibilityIdentifier("chatOverlay")
      }
      Section {
        PreferenceSlider(value: $chatFraction, title: "Landscape chat size", range: 0.25...0.65,
          step: 0.01, identifier: "chatSize") { "\(Int(($0 * 100).rounded()))%" }
      } footer: {
        Text("In portrait, chat fills the space below the video regardless of this limit.")
      }
      Section {
        let limits = PlaybackTapTiming.range
        PreferenceSlider(value: tapDelay, title: "Extra single-tap delay",
          range: Double(limits.lowerBound)...Double(limits.upperBound),
          step: Double(PlaybackTapTiming.stepMS), identifier: "playerTapDelay") { "\(Int($0.rounded())) ms" }
      } header: {
        Text("Player gestures")
      } footer: {
        Text("Swipe or double-tap the landscape video to show or hide chat. At zero, taps use normal iOS timing. A higher setting adds time before a single tap shows or hides playback controls.")
      }
    }
    .navigationTitle("General").navigationBarTitleDisplayMode(.inline)
  }
}

private struct PreferenceSlider: View {
  @Binding var value: Double
  let title: LocalizedStringKey
  let range: ClosedRange<Double>
  let step: Double
  let identifier: String
  let formatted: (Double) -> String
  // The thumb and label preview the value without relaying each tick to the
  // live video or chat behind this sheet.
  @State private var draft: Double?

  var body: some View {
    let label = formatted(draft ?? value)
    LabeledContent {
      Text(label).monospacedDigit()
    } label: { Text(title) }
    Slider(value: Binding(get: { draft ?? value }, set: {
      if draft != nil { draft = $0 }
      else if value != $0 { value = $0 }
    }), in: range, step: step) {
      Text(title)
    } onEditingChanged: { editing in
      editingChanged(editing)
    }
    .accessibilityValue(Text(label))
    .accessibilityIdentifier(identifier)
    .onDisappear { editingChanged(false) }
  }

  private func editingChanged(_ editing: Bool) {
    if editing {
      if draft == nil { draft = value }
    } else if let result = draft {
      draft = nil
      if value != result { value = result }
    }
  }
}

private struct ChatPreferencesView: View {
  let chat: ChatStore
  @AppStorage("fontSize") private var fontSize = 15.0
  @AppStorage("timestamps") private var timestamps = false
  @AppStorage("disableMentionHighlight") private var disableMentionHighlight = false
  @AppStorage("hideFlairIcons") private var hideFlairIcons = false
  @AppStorage("disableEmoteAnimations") private var disableEmoteAnimations = false
  @AppStorage("disableEmoteCombos") private var disableEmoteCombos = false
  @AppStorage("maximumChatMessages") private var maximumChatMessages = 1000
  @AppStorage("customChatHighlights") private var customHighlights = ""
  @AppStorage("hideNSFWLinks") private var hideNSFW = false
  @AppStorage("hideNSFLLinks") private var hideNSFL = false
  @AppStorage("censorChatWords") private var censorWords = false
  @AppStorage("censoredChatWords") private var censoredWords = "fuck, shit, cunt"
  @AppStorage("showWhispersInChat") private var showWhispers = false
  @AppStorage("removedChatMessages") private var removedMessages = 1
  @AppStorage("previewChatImages") private var previewImages = false
  @AppStorage("collapseChatPolls") private var collapsePolls = false
  @AppStorage("harshIgnore") private var harshIgnore = false
  @AppStorage("chatAutocomplete") private var autocomplete = true
  @AppStorage("focusChatMentions") private var focusMentions = false
  @AppStorage("highlightChatTags") private var highlightTags = false
  @AppStorage("syncWebsiteChatSettings") private var automaticSync = true
  @State private var syncResult: String?
  @State private var syncTask: Task<Void, Never>?
  @State private var openedWith: Snapshot?
  private var syncing: Bool { syncTask != nil }

  // Compare only values exposed on this page. The baseline is not used to drive
  // or persist settings; AppStorage remains authoritative.
  private struct Snapshot: Equatable {
    let local: [AnyHashable]
    let website: [AnyHashable]
  }

  private var snapshot: Snapshot {
    Snapshot(local: [fontSize, disableEmoteCombos, censoredWords],
      website: [timestamps, hideFlairIcons, collapsePolls, disableMentionHighlight, highlightTags,
        focusMentions, customHighlights, removedMessages, maximumChatMessages, disableEmoteAnimations,
        autocomplete, showWhispers, harshIgnore, chat.ignored, previewImages, hideNSFW, hideNSFL, censorWords])
  }

  var body: some View {
    Form {
      Section("Appearance") {
        Toggle("Show timestamps", isOn: $timestamps)
        Toggle("Show badges", isOn: Binding(get: { !hideFlairIcons }, set: { hideFlairIcons = !$0 }))
        Toggle("Start polls collapsed", isOn: $collapsePolls)
        PreferenceSlider(value: $fontSize, title: "Text size", range: 12...26, step: 1,
          identifier: "chatFontSize") { "\(Int($0))" }
      }
      Section("Messages") {
        Toggle("Highlight mentions of me", isOn: Binding(get: { !disableMentionHighlight }, set: { disableMentionHighlight = !$0 }))
        Toggle("Highlight tagged users", isOn: $highlightTags)
        Toggle("Focus messages mentioning me", isOn: $focusMentions)
        TextField("Highlight words, separated by commas", text: $customHighlights)
        Picker("Deleted messages", selection: $removedMessages) {
          Text("Hide").tag(0)
          Text("Show placeholder").tag(1)
          Text("Show original text").tag(2)
        }
        Stepper("Keep \(maximumChatMessages) messages", value: $maximumChatMessages, in: 100...5000, step: 100)
          .onChange(of: maximumChatMessages) { _, count in chat.setMaximumMessages(count) }
      }
      Section("Emotes") {
        Toggle("Animate emotes", isOn: Binding(get: { !disableEmoteAnimations }, set: { disableEmoteAnimations = !$0 }))
        Toggle("Combine repeated emotes", isOn: Binding(get: { !disableEmoteCombos }, set: { disableEmoteCombos = !$0 }))
      }
      Section("Interaction") {
        Toggle("Show typing suggestions", isOn: $autocomplete)
        Toggle("Show whispers in public chat", isOn: $showWhispers)
        Toggle("Hide messages mentioning ignored users", isOn: $harshIgnore)
        Button("Clear ignored users (\(chat.ignored.count))") { chat.clearIgnored() }
      }
      Section("Links and language") {
        Toggle("Load image previews", isOn: $previewImages)
        Toggle("Hide links marked NSFW", isOn: $hideNSFW)
        Toggle("Hide links marked NSFL", isOn: $hideNSFL)
        Toggle("Censor words", isOn: $censorWords)
        if censorWords { TextField("Words to censor, separated by commas", text: $censoredWords) }
      }
      if chat.hasSession {
        Section("Website settings") {
          Toggle("Sync chat settings with Destiny.gg", isOn: $automaticSync)
            .onChange(of: automaticSync) { _, enabled in if enabled { sync(save: false) } }
          if !automaticSync {
            Button("Load from Destiny.gg") { sync(save: false) }.disabled(syncing)
            Button("Save to Destiny.gg") { sync(save: true) }.disabled(syncing)
          }
          if syncing { ProgressView() }
          if let syncResult { Text(syncResult).font(.caption) }
        }
      }
    }.navigationTitle("Chat").navigationBarTitleDisplayMode(.inline)
      .onAppear { openedWith = snapshot }
      .task { chat.refreshSessionStatus() }
      .onDisappear { finishVisit() }
  }

  private func finishVisit() {
    guard let openedWith else { return }
    let final = snapshot
    guard final != openedWith else { return }
    chat.settingsChanged()
    guard final.website != openedWith.website, automaticSync, chat.hasSession, let identity = chat.identity else { return }
    let pending = syncTask
    Task {
      await pending?.value
      // An explicit successful load updates the baseline; don't echo it back.
      if self.openedWith?.website != snapshot.website {
        await saveChangedWebsitePreferences(for: chat, identity: identity)
      }
    }
  }

  private func sync(save: Bool) {
    guard syncTask == nil else { return }
    syncTask = Task {
      defer { syncTask = nil }
      do {
        if save {
          try await ChatPreferences.save(from: chat)
        } else {
          try await ChatPreferences.load(into: chat)
          // Server settings have been reapplied and the chat refreshed.
          openedWith = snapshot
        }
        syncResult = save ? "Website settings saved." : "Website settings loaded."
      } catch { syncResult = error.localizedDescription }
    }
  }
}

private struct NotificationPreferencesView: View {
  let chat: ChatStore
  @AppStorage("notifyChatWhispers") private var notifyWhispers = false
  @AppStorage("notifyChatMentions") private var notifyMentions = false
  @State private var failure: String?
  @State private var openedWith: (whispers: Bool, mentions: Bool)?
  @State private var authorization: Task<Void, Never>?
  private var alerts: (Bool, Bool) { (notifyWhispers, notifyMentions) }
  var body: some View {
    Form {
      Section {
        Toggle("Whispers", isOn: $notifyWhispers)
        Toggle("Mentions", isOn: $notifyMentions)
      } header: { Text("Chat alerts") } footer: {
        Text("Notifications arrive while Streamstiny is active. Chat pauses in the background.")
      }
      if let failure { Text(failure).foregroundStyle(.secondary) }
    }
    .navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
    .onAppear { openedWith = alerts }
    .onChange(of: notifyWhispers) { _, enabled in if enabled { authorizeAlerts() } }
    .onChange(of: notifyMentions) { _, enabled in if enabled { authorizeAlerts() } }
    .onDisappear {
      guard let openedWith, alerts != openedWith,
        ChatPreferences.automaticSync, chat.hasSession, let identity = chat.identity else { return }
      let pending = authorization
      Task {
        await pending?.value
        if alerts != openedWith { await saveChangedWebsitePreferences(for: chat, identity: identity) }
      }
    }
  }

  private func authorizeAlerts() {
    guard authorization == nil else { return }
    authorization = Task {
      defer { authorization = nil }
      do {
        if try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) == false {
          notifyWhispers = false; notifyMentions = false
          failure = "Notifications are disabled in iOS Settings."
        }
      } catch { failure = error.localizedDescription }
    }
  }
}

@MainActor private func saveChangedWebsitePreferences(for chat: ChatStore, identity: String) async {
  guard ChatPreferences.automaticSync, chat.identity == identity, chat.refreshSessionStatus() else { return }
  do { try await ChatPreferences.save(from: chat) }
  catch is CancellationError {} catch { chat.error = "Website settings: " + error.localizedDescription }
}

private struct AccountPreferencesView: View {
  let chat: ChatStore
  @State private var twitch = TwitchAccount.shared
  @State private var destinySignIn = false
  @State private var twitchSignIn = false
  @State private var failure: String?
  @AppStorage("destinyLogin") private var destinyLogin = ""
  var body: some View {
    Form {
      AccountSection(service: "Destiny.gg", username: chat.hasSession ? chat.identity ?? (destinyLogin.isEmpty ? nil : destinyLogin) : nil,
        signIn: { destinySignIn = true }, signOut: {
          do {
            try DestinyAccount.signOut()
            chat.refreshSessionStatus()
            Task { await chat.restart() }
          } catch { failure = error.localizedDescription }
        })
      AccountSection(service: "Twitch", username: twitch.linked ? twitch.login ?? "Twitch account" : nil,
        signIn: { twitchSignIn = true }, signOut: { Task { await twitch.signOut() } })
      if let failure { Section { Text(failure).font(.callout).foregroundStyle(.secondary) } }
      if let message = twitch.message { Section { Text(message).font(.callout).foregroundStyle(.secondary) } }
    }.navigationTitle("Accounts").navigationBarTitleDisplayMode(.inline)
      .task { chat.refreshSessionStatus() }
      .sheet(isPresented: $destinySignIn) { DestinyLoginView(chat: chat) }
      .sheet(isPresented: $twitchSignIn) {
        NavigationStack {
          TwitchLoginView { twitchSignIn = false }
            .navigationTitle("Twitch sign-in").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { twitchSignIn = false } } }
        }
      }
  }
}

private struct AccountSection: View {
  let service: String
  let username: String?
  let signIn: () -> Void
  let signOut: () -> Void
  var body: some View {
    Section(service) {
      Button(action: signIn) {
        Label {
          Text(username.map { "Signed in as \($0)" } ?? "Sign in to \(service)")
            .foregroundStyle(username == nil ? Color.accentColor : Color.primary)
        } icon: {
          Image(systemName: username == nil ? "person.crop.circle" : "checkmark.circle.fill")
            .foregroundStyle(username == nil ? Color.accentColor : Color.green)
        }
      }.disabled(username != nil)
      if username != nil {
        Button(role: .destructive, action: signOut) { Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right") }
      }
    }
  }
}
