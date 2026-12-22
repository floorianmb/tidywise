import SwiftUI

/// What Tidywise noticed about your decisions – offered once, at the top of the Review page.
struct HintCards: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ForEach(state.hints.topics) { hint in
            HintCard(symbol: "folder.badge.plus",
                     title: "\(hint.ids.count) files would fit a new topic “\(hint.name)”",
                     text: names(hint.files),
                     accept: "Create topic", acceptHelp: "Create the topic and give it to these files",
                     onAccept: { state.createTopic(hint) }, onDismiss: { state.dismissTopic(hint) })
        }
        ForEach(state.hints.rules) { hint in
            HintCard(symbol: "arrow.triangle.branch",
                     title: "Always sort files from \(hint.domain) into “\(state.config.topicName(hint.topic))”?",
                     text: "You chose this topic for \(hint.count) files from there.",
                     accept: "Always", acceptHelp: "You can remove the rule under Settings › Rules",
                     onAccept: { state.acceptRule(hint) }, onDismiss: { state.dismissRule(hint) })
        }
    }

    private func names(_ files: [String]) -> String {
        files.prefix(3).joined(separator: ", ") + (files.count > 3 ? " and \(files.count - 3) more" : "")
    }
}

private struct HintCard: View {
    @Environment(AppState.self) private var state
    let symbol: String
    let title: String
    let text: String
    let accept: String
    let acceptHelp: String
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            IconBadge(symbol: symbol, color: DS.accent, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Button("No thanks", action: onDismiss)
                Button(accept, action: onAccept).buttonStyle(.borderedProminent).help(acceptHelp)
            }
            .controlSize(.large)
            .disabled(state.runningCommand != nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// “Better name: 2026-11 Electricity bill.pdf” with a button to take it – for suggestions and sorted files.
struct NameSuggestion: View {
    @Environment(AppState.self) private var state
    let file: FileItem

    var body: some View {
        if let name = file.newName, !name.isEmpty {
            HStack(spacing: 8) {
                Label("Better name: \(name)", systemImage: "character.cursor.ibeam").font(.callout).lineLimit(1).truncationMode(.middle)
                    .help("The AI suggests this name: \(name)")
                Button("Rename") { state.acceptName(file) }
                    .help(file.status == "planned" ? "The file gets this name when it moves" : "Rename the file now")
                Button { state.dismissName(file) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Keep the current name")
                    .accessibilityLabel("Keep the name \(file.name)")
            }
            .controlSize(.small)
            .disabled(state.runningCommand != nil)
        } else if file.name != file.originalName {
            HStack(spacing: 8) {
                Text(file.status == "planned" ? "Still called \(file.originalName)" : "Was called \(file.originalName)")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Button(file.status == "planned" ? "Keep that name" : "Use the old name") { state.restoreName(file) }.controlSize(.small)
            }
            .disabled(state.runningCommand != nil)
        }
    }
}
