import AppKit
import SwiftUI

/// The window behind the menu bar icon – the app asks it whether anyone is looking (see `AppState.isOnScreen`).
@MainActor
enum MenuPanel {
    static weak var window: NSWindow?
    static var isOpen: Bool { window?.isVisible == true }
}

private struct MenuPanelAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { MenuPanel.window = window } }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { if let window = view.window { MenuPanel.window = window } }
    }
}

/// The small window in the menu bar: how things stand, and the answer to “where did that file go?” –
/// a search over everything Tidywise sorted and the files it moved most recently, one click from Finder.
struct MenuBarView: View {
    @Environment(AppState.self) private var state
    @ViewState private var search: String
    /// What was news when the menu opened. It stays marked while the menu is open – the count next to the
    /// icon clears right away.
    /// Only for the screenshots: the real menu takes its news from the app (`AppState.menuNews`).
    private let shownNews: Set<Int>?
    private var newIDs: Set<Int> { shownNews ?? state.menuNews }
    @ViewState private var hoverID: Int?
    @FocusState private var searchFocused: Bool

    private static let recentLimit = 5
    private static let searchLimit = 6

    /// The arguments exist for the screenshots (`Snapshot`); the real menu starts empty.
    init(search: String = "", newIDs: Set<Int> = [], hoverID: Int? = nil) {
        _search = ViewState(initialValue: search)
        shownNews = Snapshot.directory == nil ? nil : newIDs
        _hoverID = ViewState(initialValue: hoverID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if state.health == .working { progress }
            searchField
            fileList
            feedback
            if state.reviewCount > 0 { reviewButton }
            if let release = Updater.shared.available { updateButton(release) }
            aiSwitch
            Divider()
            buttons
        }
        .padding(16)
        .frame(width: 340)
        .background(MenuPanelAccessor())
        .onAppear(perform: opened)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === MenuPanel.window { opened() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === MenuPanel.window { closed() }
        }
    }

    private func opened() {
        searchFocused = true
        state.menuOpened()
    }

    private func closed() {
        guard Snapshot.directory == nil else { return }
        search = ""
        state.menuClosed()
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: symbol, color: state.healthColor, size: 36, round: true)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.healthTitle).font(.system(size: 15, weight: .semibold, design: .rounded))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
    }

    private var progress: some View {
        let a = state.activity?.isAlive == true ? state.activity : nil
        return VStack(alignment: .leading, spacing: 5) {
            ProgressBar(value: a?.progress)
            if let d = a?.done, let t = a?.total {
                Text("\(d.formatted(Format.integer)) of \(t.formatted(Format.integer)) done")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Where did it go? Name, topic or folder", text: $search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { if let first = results.first { state.reveal(first) } }
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help("Clear")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DS.fill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }
    private var results: [FileItem] { state.find(search, limit: Self.searchLimit + 1) }

    @ViewBuilder private var fileList: some View {
        if isSearching {
            let hits = results
            if hits.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    listNote("Tidywise doesn't know a file matching “\(search.trimmingCharacters(in: .whitespaces))”. "
                             + "Try part of the name, a topic or the folder it was in.")
                    // Tidywise only knows what it moved – the file may simply be somewhere else on the Mac.
                    Button {
                        NSWorkspace.shared.showSearchResults(forQueryString: search.trimmingCharacters(in: .whitespaces))
                    } label: { Label("Search the whole Mac", systemImage: "magnifyingglass") }
                        .buttonStyle(.borderless)
                        .tint(DS.accent)
                        .font(.callout)
                        .padding(.leading, 8)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(hits.prefix(Self.searchLimit)) { row($0) }
                    // The Files page lists what was sorted – offer it only when it has more of that than fits here.
                    let sorted = state.find(search, limit: 500, sortedOnly: true).count
                    if sorted > hits.prefix(Self.searchLimit).filter({ $0.status == "moved" }).count {
                        Button(sorted == 1 ? "Show it on the Files page" : "Show all \(sorted) sorted files that match") {
                            state.fileSearch = search
                            show(.files)
                        }
                        .buttonStyle(.borderless)
                        .tint(DS.accent)
                        .font(.caption)
                        .padding(.leading, 8)
                        .padding(.top, 3)
                    }
                }
            }
        } else {
            let recent = Array(state.movedByDate.prefix(max(Self.recentLimit, min(newIDs.count, 8))))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(newIDs.isEmpty ? "Recently sorted" : (newIDs.count == 1 ? "1 sorted since you last looked" : "\(newIDs.count) sorted since you last looked"))
                        .font(newIDs.isEmpty ? .caption.weight(.semibold) : .callout.weight(.semibold))
                        .foregroundStyle(newIDs.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(DS.accent))
                    Spacer()
                    if !recent.isEmpty {
                        Button { state.openRecentFolder() } label: { Label("Recent folder", systemImage: "clock.arrow.circlepath") }
                            .buttonStyle(.borderless)
                            .tint(DS.accent)
                            .font(.caption)
                            .help("A folder with shortcuts to everything sorted in the last two weeks – it also works in every Open dialog")
                    }
                }
                .padding(.horizontal, 8)
                if recent.isEmpty {
                    listNote("Nothing sorted yet. What Tidywise moves shows up here – one click takes you to it.")
                } else {
                    VStack(spacing: 2) { ForEach(recent) { row($0) } }
                }
            }
        }
    }

    private func listNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    /// One file: a click shows it in Finder; on hover, open it or put it back.
    private func row(_ file: FileItem) -> some View {
        let hovered = hoverID == file.id
        return HStack(spacing: 4) {
            Button { state.reveal(file) } label: {
                HStack(spacing: 9) {
                    FileIconView(ext: file.ext, size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            if newIDs.contains(file.id) { Circle().fill(DS.accent).frame(width: 6, height: 6) }
                            Text(file.name).font(.callout).lineLimit(1).truncationMode(.middle)
                        }
                        place(file)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show in Finder")

            if hovered, file.status == "moved" {
                Button("Open") { state.open(file) }
                Button("Put back") { state.undo(file) }
                    .help("Move it back to \(file.originName). Tidywise then leaves it there.")
                    .disabled(state.runningCommand != nil)
            } else if hovered, file.status == "kept" {
                Button("Let Tidywise sort it") { state.unkeep(file) }.disabled(state.runningCommand != nil)
            } else if file.status == "moved" {
                Text(Format.shortRelative(file.movedAt)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .font(.caption.weight(.medium))
        .tint(DS.accent)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(hovered ? DS.fill : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { inside in
            if inside { hoverID = file.id } else if hoverID == file.id { hoverID = nil }
        }
        // The same choices without hovering: right-click, and for VoiceOver.
        .contextMenu { rowActions(file) }
        .accessibilityElement(children: .combine)
        .accessibilityActions { rowActions(file) }
    }

    @ViewBuilder private func rowActions(_ file: FileItem) -> some View {
        Button("Show in Finder") { state.reveal(file) }
        if file.status == "moved" {
            Button("Open") { state.open(file) }
            Button("Put back in \(file.originName)") { state.undo(file) }.disabled(state.runningCommand != nil)
        } else if file.status == "kept" {
            Button("Let Tidywise sort it") { state.unkeep(file) }.disabled(state.runningCommand != nil)
        }
    }

    /// Where it was and where it is now – the sentence that answers the question.
    @ViewBuilder private func place(_ file: FileItem) -> some View {
        switch file.status {
        case "moved":
            HStack(spacing: 4) {
                Text(file.originName)
                Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold))
                Text(file.isInInbox ? "Inbox" : state.config.topicName(file.topic))
                    .foregroundStyle(Color.topic(file.isInInbox ? "_inbox" : file.topic))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        case "kept":
            Text("Stays in \(file.originName) – you asked Tidywise to leave it").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        default:
            Text("Still in \(file.originName) · waiting for your OK").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// What the last click did – the main window may be closed, so say it here.
    @ViewBuilder private var feedback: some View {
        if let command = state.runningCommand {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("\(command) …").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 8)
        } else if let r = state.result {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: r.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(r.failed ? DS.attention : DS.ok)
                Text(r.summary ?? r.title)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, r.followUp == nil ? (r.failed ? 18 : 0) : 92)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background((r.failed ? DS.attention : DS.ok).opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if let follow = r.followUp {
                    Button(follow.title) { state.perform(follow) }.buttonStyle(.borderless).font(.caption.weight(.medium)).tint(DS.accent)
                        .padding(.trailing, 10).padding(.top, 7)
                } else if r.failed {
                    Button { state.result = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                        .padding(.trailing, 8).padding(.top, 7).help("Dismiss")
                }
            }
            .task(id: r) {
                // Good news goes away by itself (a little later when it offers a way back); a problem stays until read.
                guard Snapshot.directory == nil, !r.failed else { return }
                try? await Task.sleep(for: .seconds(r.followUp == nil ? 6 : 12))
                if !Task.isCancelled, state.result == r { state.result = nil }
            }
        }
    }

    private var reviewButton: some View {
        Button { show(.review) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checklist").foregroundStyle(DS.attention)
                Text(state.reviewCount == 1 ? "Review 1 file" : "Review \(state.reviewCount) files").font(.callout.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DS.attention.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func updateButton(_ release: Updater.Release) -> some View {
        Button { Updater.shared.present() } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.app.fill").foregroundStyle(Color.accentColor)
                Text("Tidywise \(release.version) is available").font(.callout.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var aiSwitch: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { state.aiEnabled }, set: { state.setAIEnabled($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("AI").font(.callout.weight(.semibold))
                    Text(aiDetail).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .toggleStyle(.switch)
            .disabled(state.stopping)
            .help(state.aiEnabled ? "Turning it off stops running work and frees memory right away"
                                  : "Turn it on and Tidywise sorts \(state.intervalText) again")
            MemoryBar(used: state.memoryUsed, model: state.modelRAM, total: state.memoryTotal, compact: true)
        }
        .well(padding: 10)
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button { show(state.page) } label: { Text("Open Tidywise").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
            Button { state.scan() } label: { Image(systemName: "arrow.clockwise") }
                .help("Check for new files")
                .disabled(!state.canScan)
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit Tidywise – then nothing is sorted in the background either")
        }
        .controlSize(.large)
    }

    // MARK: Words

    private var symbol: String {
        switch state.health {
        case .starting: "hourglass"
        case .setup: "sparkles"
        case .paused: "moon.zzz.fill"
        case .offline: "bolt.slash.fill"
        case .noModel: "arrow.down.circle.fill"
        case .working: "sparkles"
        case .needsReview: "tray.full.fill"
        case .noService: "clock.badge.exclamationmark.fill"
        case .ok: "checkmark"
        }
    }

    private var detail: String {
        switch state.health {
        case .starting: "Loading data"
        case .setup: "Open Tidywise to set it up"
        case .paused: state.stopping ? "Stopping …" : "Won't sort anything until you turn it on"
        case .offline: "\(state.serverName) isn't running"
        case .noModel where !state.config.usesOllama: "Pick a model in Settings"
        case .noModel: state.download.map { $0.failed ? "Download failed" : $0.detail } ?? "Open Tidywise to download it"
        case .working: state.activity?.isAlive == true ? (state.activity?.label ?? state.activity?.task ?? "") : (state.runningCommand ?? "")
        case .noService: "Only sorts when you ask"
        case .needsReview, .ok: "Last checked \(Format.relative(state.lastRun))"
        }
    }

    private var aiDetail: String {
        if state.stopping { return "Turning off …" }
        if !state.aiEnabled { return "Off · uses no memory" }
        var parts: [String] = [state.modelLoaded != nil ? "Uses \(Format.bytes(state.modelRAM))" : "Asleep until the next run"]
        if let tps = state.isWorking ? state.lastCall?.tokensPerSecond : state.averageTokensPerSecond {
            parts.append("\(Format.number(tps, digits: 0)) tokens/s")
        }
        return parts.joined(separator: " · ")
    }

    private func show(_ page: Page) {
        state.page = page
        MainWindow.show()
    }
}
