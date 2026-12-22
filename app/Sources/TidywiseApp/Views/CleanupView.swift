import SwiftUI

/// What can go: files that exist twice, and installers nobody needs any more. Nothing goes without a click.
struct CleanupView: View {
    @Environment(AppState.self) private var state
    @ViewState private var asking: Question?

    /// “Really all of them?” – asked before more than one file goes at once.
    private struct Question {
        let title: String
        let items: [CleanupReport.Item]
    }

    var body: some View {
        PageScroll("Clean up", subtitle: "Files you have twice and installers you no longer need. Nothing goes to the Trash until you say so.") {
            Button { state.loadCleanup() } label: { Label("Look again", systemImage: "arrow.clockwise") }
                .disabled(state.cleanupBusy || state.runningCommand != nil)
        } content: {
            if let report = state.cleanup {
                found(report)
            } else if let error = state.cleanupError {
                Notice(text: error.isEmpty ? "Tidywise couldn't look for duplicates." : error,
                       systemImage: "exclamationmark.triangle.fill", tint: DS.attention)
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Comparing files …").foregroundStyle(.secondary)
                    Spacer()
                }
                .card()
            }
        }
        .onAppear { state.loadCleanup() }
        .alert(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let items = asking?.items { state.trash(items) }
                asking = nil
            }
            Button("Cancel", role: .cancel) { asking = nil }
        } message: {
            Text("They stay in the Trash until you empty it.")
        }
    }

    @ViewBuilder private func found(_ report: CleanupReport) -> some View {
        if report.isEmpty {
            EmptyState(symbol: "checkmark", title: "Nothing to clean up",
                       text: "No file exists twice, and there are no installers older than 30 days.")
                .card(padding: 0)
        } else {
            Label("Up to \(Format.fileSize(report.bytes)) to gain", systemImage: "internaldrive")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
        }

        if !report.duplicates.isEmpty {
            SectionHeader("Twice or more", detail: "\(report.duplicates.count)") {
                if report.extraCopies.count > 1 {
                    Button("Remove all extra copies") {
                        asking = Question(title: "Move \(report.extraCopies.count) extra copies to the Trash?", items: report.extraCopies)
                    }
                    .disabled(state.runningCommand != nil)
                }
            }
            ForEach(report.duplicates, id: \.first?.path) { DuplicateCard(copies: $0) }
        }

        if !report.installers.isEmpty {
            SectionHeader("Old installers", detail: "\(report.installers.count)") {
                if report.installers.count > 1 {
                    Button("Remove all") {
                        asking = Question(title: "Move \(report.installers.count) installers to the Trash?", items: report.installers)
                    }
                    .disabled(state.runningCommand != nil)
                }
            }
            Text("Once an app is installed, its installer is no longer needed. These are older than 30 days.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, -8)
            VStack(spacing: 2) {
                ForEach(report.installers) { item in
                    HStack(spacing: 11) {
                        FileIconView(ext: (item.name as NSString).pathExtension.lowercased(), size: 28)
                        CleanupLabel(item: item, title: item.name)
                        Spacer(minLength: 12)
                        Text(Format.fileSize(item.size)).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                        TrashButton(item: item)
                    }
                    .hoverHighlight()
                }
            }
            .card()
        }
    }
}

/// The same content several times: which one stays, and which ones can go.
private struct DuplicateCard: View {
    let copies: [CleanupReport.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let first = copies.first {
                HStack(spacing: 12) {
                    FileIconView(ext: (first.name as NSString).pathExtension.lowercased(), size: 34)
                    Text(first.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text("\(copies.count) × \(Format.fileSize(first.size))").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                ForEach(copies) { item in
                    HStack(spacing: 11) {
                        CleanupLabel(item: item, title: item.name)
                        Spacer(minLength: 12)
                        if item == first {
                            Label("Stays", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                        } else {
                            TrashButton(item: item)
                        }
                    }
                    .hoverHighlight()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

private struct CleanupLabel: View {
    @Environment(AppState.self) private var state
    let item: CleanupReport.Item
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).lineLimit(1).truncationMode(.middle)
            Text("in \(place) · \(Format.relative(item.addedAt))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .help(Paths.short(item.path))
    }

    private var place: String {
        guard item.sorted else { return Paths.folderName(of: item.path) }
        return item.topic.map { "topic “\(state.config.topicName($0))”" } ?? "the inbox"
    }
}

private struct TrashButton: View {
    @Environment(AppState.self) private var state
    let item: CleanupReport.Item

    var body: some View {
        HStack(spacing: 8) {
            Button { state.revealPath(item.path) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show \(item.name) in Finder")
            Button("Move to Trash") { state.trash([item]) }
                .controlSize(.small)
                .disabled(state.runningCommand != nil)
        }
    }
}
