import SwiftUI

struct StreamMenu: View {
  let library: StreamLibrary
  let controls: PlaybackControls
  let addStream: () -> Void
  @AppStorage("enableStreamPinning") private var enablePinning = true

  var body: some View {
    @Bindable var controls = controls
    Button { controls.menuPresented = true } label: {
      Image(systemName: "line.3.horizontal").frame(width: 44, height: 44)
    }
    .accessibilityLabel("Choose stream")
    .popover(isPresented: $controls.menuPresented, arrowEdge: .top) {
      let directory = library.directory
      let names = Dictionary(directory.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      List {
        Section("Now Playing") {
          row(library.selected, name: library.name(for: library.selected),
            pinned: enablePinning && library.pinned.contains { $0.id == library.selected.id })
        }
        let pinned = enablePinning ? library.pinned.filter { $0.id != library.selected.id } : []
        if !pinned.isEmpty {
          Section("Pinned") {
            ForEach(pinned) { item in row(item.source, name: names[item.id] ?? item.name, pinned: true) }
          }
        }
        let pinnedIDs = Set(pinned.map(\.id))
        let live = directory.filter { $0.id != library.selected.id && !pinnedIDs.contains($0.id) }
        if !live.isEmpty {
          Section("Live streams") {
            ForEach(live) { item in row(item.source, name: item.name, pinned: false) }
          }
        }
        Button {
          controls.menuPresented = false
          addStream()
        } label: { Label("Add stream", systemImage: "plus") }
      }
      .listStyle(.insetGrouped)
      .frame(idealWidth: 360, idealHeight: 436)
      .presentationCompactAdaptation(.popover)
      .tint(.blue)
      .foregroundStyle(Color.primary)
    }
  }

  private func row(_ source: StreamSource, name: String, pinned: Bool) -> some View {
    HStack {
      Button {
        library.select(source)
        controls.menuPresented = false
      } label: {
        HStack {
          VStack(alignment: .leading) {
            Text(name).foregroundStyle(.primary).multilineTextAlignment(.leading)
            Text(source.provider.rawValue).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Image(systemName: source.id == library.selected.id ? "play.fill" : "play.rectangle")
        }.contentShape(Rectangle())
      }.accessibilityLabel("Play " + name)
      if enablePinning {
        Button { library.togglePin(source) } label: {
          Image(systemName: pinned ? "pin.fill" : "pin").frame(width: 44, height: 44)
        }
        .accessibilityLabel((pinned ? "Unpin " : "Pin ") + name)
        .accessibilityIdentifier("pin-" + source.id)
      }
    }.buttonStyle(.borderless)
  }
}
