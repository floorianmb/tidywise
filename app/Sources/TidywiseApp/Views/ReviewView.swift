import SwiftUI

/// Everything that needs a decision: confirm suggestions, assign what's uncertain.
struct ReviewView: View {
    @Environment(AppState.self) private var state
    @ViewState private var dropping = false

    var body: some View {
        PageScroll("Review", subtitle: subtitle) {
            HintCards()

            if state.planned.isEmpty && state.inbox.isEmpty && state.hints.isEmpty {
                EmptyState(symbol: "checkmark", title: "Nothing to review",
                           text: "New loose files show up here\(state.config.minAgeMinutes < 1 ? "" : " once they've been unchanged for \(state.config.minAgeText)"). Last checked \(Format.relative(state.lastRun)).",
                           actionTitle: state.canScan ? "Check for new files" : nil) { state.scan() }
                    .card(padding: 0)
            }

            if !state.planned.isEmpty {
                SectionHeader("Suggestions", detail: "\(state.planned.count)") {
                    if state.planned.count > 1 {
                        Button { state.applyAll() } label: { Label("Move all", systemImage: "checkmark") }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.runningCommand != nil)
                    }
                }
                ForEach(state.planned) { SuggestionCard(file: $0) }
            }

            if !state.inbox.isEmpty {
                SectionHeader("In the inbox", detail: "\(state.inbox.count)")
                Text("Tidywise wasn't sure about these. Choose a topic – the file then moves to the matching folder.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, -8)
                ForEach(state.inbox) { InboxCard(file: $0) }
            }

            if !state.config.autoApply, !state.planned.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "lightbulb")
                    Text("Tired of confirming? In")
                    Button("Settings") { state.openSettings(.rules) }.buttonStyle(.link)
                    Text("you can let Tidywise move clear cases on its own.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            }

            if state.kept.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "pin")
                    Text("Should a file stay where it is? Drop it here, or")
                    Button("choose it") { state.chooseFilesToKeep() }.buttonStyle(.link)
                    Text("– Tidywise then never moves or reads it.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            } else {
                KeptSection()
            }
        }
        // A file dragged in from Finder stays where it is – also one Tidywise hasn't got to yet.
        .dropDestination(for: URL.self) { urls, _ in
            state.keepFiles(at: urls.filter(\.isFileURL).map(\.path))
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(DS.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(RoundedRectangle(cornerRadius: 14).fill(DS.accent.opacity(0.08)))
                    .overlay { Label("Drop to leave it where it is", systemImage: "pin.fill").font(.title3.weight(.semibold)).foregroundStyle(DS.accent) }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }

    private var subtitle: String {
        if state.config.autoApply {
            let asking = state.config.askFirstNames
            return "Tidywise moves files on its own once they have waited long enough. Here you see what it is about to move"
                + (asking.isEmpty ? " and what it wasn't sure about." : ", what it wasn't sure about – and everything from \(asking), which \(asking.contains(" and ") ? "ask" : "asks") first.")
        }
        return "Tidywise suggests where a file belongs – nothing is moved until you agree."
    }
}

/// A suggestion read as a sentence: this file · from this folder → into this topic.
struct SuggestionCard: View {
    @Environment(AppState.self) private var state
    let file: FileItem

    private var goesToInbox: Bool {
        file.topic == "new" || file.topic == "neu" || file.confidence < state.config.minConfidence
            || !state.config.topics.contains(where: { $0.slug == file.topic })
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            FileIconView(ext: file.ext, size: 40)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if !file.summary.isEmpty {
                        Text(file.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 8) {
                    Label(Paths.folderName(of: file.origPath), systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    TopicMenu(file: file) {
                        TopicPill(slug: goesToInbox ? "_inbox" : file.topic,
                                  name: goesToInbox ? "Inbox" : state.config.topicName(file.topic), chevron: true)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Choose a different topic")
                    ConfidenceLabel(value: file.confidence, threshold: state.config.minConfidence)
                    if let idea = file.newTopic, !idea.isEmpty {
                        TagChip(text: "Idea for a new topic: \(idea)")
                    }
                }
                NameSuggestion(file: file)
                if state.config.autoApply {  // what happens if nobody clicks
                    Label(state.config.asksFirst((file.origPath as NSString).deletingLastPathComponent)
                            ? "Waits for your OK – \(file.originName) asks first"
                            : "Moves on its own soon – unless you leave it here",
                          systemImage: state.config.asksFirst((file.origPath as NSString).deletingLastPathComponent) ? "hand.raised" : "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Button("Leave here") { state.keep(file) }
                    .help("Keep it in \(file.originName). Tidywise won't suggest it again – you can take that back further down this page.")
                Button(goesToInbox ? "To inbox" : "Move") { state.apply([file.id]) }
                    .buttonStyle(.borderedProminent)
                    .help(goesToInbox ? "The AI is unsure – the file goes to the inbox until you choose a topic"
                                      : "Move to “\(state.config.topicName(file.topic))”")
            }
            .controlSize(.large)
            .disabled(state.runningCommand != nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct InboxCard: View {
    @Environment(AppState.self) private var state
    let file: FileItem

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            FileIconView(ext: file.ext, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                if !file.summary.isEmpty {
                    Text(file.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if let idea = file.newTopic, !idea.isEmpty {
                    TagChip(text: "Idea for a new topic: \(idea)").padding(.top, 2)
                }
                NameSuggestion(file: file).padding(.top, 2)
            }
            Spacer(minLength: 12)
            Button { state.reveal(file) } label: { Image(systemName: "folder") }
                .help("Show in Finder")
                .accessibilityLabel("Show \(file.name) in Finder")
            TopicMenu(file: file) { Text("Choose topic") }
                .fixedSize()
        }
        .controlSize(.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// Files the person wants left alone – listed so that the decision is visible and can be taken back.
struct KeptSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Collapsible(state.kept.count == 1 ? "1 file stays where it is" : "\(state.kept.count) files stay where they are",
                    detail: "Files you left here, put back or dropped onto this page. Tidywise doesn't move, read or suggest them.",
                    systemImage: "pin", startsOpen: Snapshot.directory != nil || state.kept.count <= 3) {
            VStack(spacing: 2) {
                ForEach(state.kept) { f in
                    HStack(spacing: 11) {
                        FileIconView(ext: f.ext, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.name).lineLimit(1).truncationMode(.middle)
                            Text("in \(f.originName)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Button { state.reveal(f) } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless)
                            .help("Show in Finder")
                            .accessibilityLabel("Show \(f.name) in Finder")
                        Button("Let Tidywise sort it") { state.unkeep(f) }
                            .controlSize(.small)
                            .disabled(state.runningCommand != nil)
                            .help(f.topic == nil ? "Let Tidywise look at it on its next check"
                                                 : "Make it a suggestion again – Tidywise remembers where it wanted to put it")
                    }
                    .hoverHighlight()
                }
                HStack(spacing: 4) {
                    Button { state.chooseFilesToKeep() } label: { Label("Add a file …", systemImage: "plus") }
                        .buttonStyle(.borderless)
                        .disabled(state.runningCommand != nil)
                    Text("or drop one anywhere on this page").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, 6)
            }
        }
    }
}
