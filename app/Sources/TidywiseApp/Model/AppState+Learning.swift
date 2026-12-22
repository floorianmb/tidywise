import Foundation

/// A rule: files downloaded from this website always get this topic.
struct TopicRule: Codable, Hashable, Identifiable {
    let domain: String
    let topic: String
    var id: String { domain }
}

/// What Tidywise can offer after watching what you decide. The CLI works it out and leaves it in the database.
struct Hints: Decodable, Equatable {
    struct Rule: Decodable, Equatable, Identifiable {
        let domain: String
        let topic: String
        let count: Int
        var id: String { domain }
    }

    struct NewTopic: Decodable, Equatable, Identifiable {
        let name: String
        let ids: [Int]
        let files: [String]
        let description: String
        var id: String { name }
    }

    var rules: [Rule] = []
    var topics: [NewTopic] = []
    var isEmpty: Bool { rules.isEmpty && topics.isEmpty }

    static func decode(_ text: String?) -> Hints {
        guard let data = text?.data(using: .utf8) else { return Hints() }
        return (try? JSONDecoder().decode(Hints.self, from: data)) ?? Hints()
    }
}

/// What `tidywise cleanup --as-json` reports.
struct CleanupReport: Decodable, Equatable {
    struct Item: Decodable, Equatable, Identifiable {
        let path: String
        let name: String
        let size: Int64
        let added: Double
        let sorted: Bool
        let topic: String?
        var id: String { path }
        var addedAt: Date { Date(timeIntervalSince1970: added) }
    }

    /// Files with the same content; the first of each group is the one to keep.
    var duplicates: [[Item]] = []
    var installers: [Item] = []
    var bytes: Int64 = 0
    var isEmpty: Bool { duplicates.isEmpty && installers.isEmpty }
    var extraCopies: [Item] { duplicates.flatMap { $0.dropFirst() } }
}

extension AppState {
    // MARK: Offers

    func acceptRule(_ hint: Hints.Rule) {
        runCLI("Always sort \(hint.domain)", ["rules", "add", hint.domain, hint.topic]) { [self] in
            "Files from \(hint.domain) now always go to “\(config.topicName(hint.topic))”. You can change that under Settings › Rules."
        }
    }

    func dismissRule(_ hint: Hints.Rule) {
        runCLI("No rule for \(hint.domain)", ["rules", "dismiss", hint.domain]) { "Tidywise won't offer this rule again." }
    }

    func createTopic(_ hint: Hints.NewTopic) {
        let ids = hint.ids.map(String.init).joined(separator: ",")
        runCLI("New topic “\(hint.name)”", ["topic", "add", hint.name, "--description=\(hint.description)", "--files", ids]) {
            "“\(hint.name)” is a topic now. Give it a better description under Settings › Topics, so the AI gets it right."
        }
    }

    func dismissTopic(_ hint: Hints.NewTopic) {
        runCLI("No topic “\(hint.name)”", ["topic", "dismiss", hint.name]) { "Tidywise won't offer this topic again." }
    }

    // MARK: Better names

    func acceptName(_ file: FileItem) {
        guard let name = file.newName else { return }
        runCLI("Rename \(file.name)", ["rename", "\(file.id)"],
               followUp: .init(title: "Undo", args: ["rename", "\(file.id)", "--back"], done: "It's called \(file.originalName) again.")) {
            file.status == "planned" ? "It gets the name “\(name)” when it moves." : "It's now called “\(name)”."
        }
    }

    func dismissName(_ file: FileItem) {
        runCLI("Keep the name \(file.name)", ["rename", "\(file.id)", "--dismiss"]) { "\(file.name) keeps its name." }
    }

    func restoreName(_ file: FileItem) {
        runCLI("Rename \(file.name)", ["rename", "\(file.id)", "--back"]) { "It's called “\(file.originalName)” again." }
    }

    // MARK: Cleaning up

    /// Looks for duplicates and old installers. Only on request: comparing files means reading them.
    func loadCleanup() {
        guard !cleanupBusy, cliInstalled, Snapshot.directory == nil else { return }
        cleanupBusy = true
        cleanupError = nil
        Task {
            let r = await Shell.runAsync(Paths.cli.path, ["cleanup", "--as-json"])
            // Only the last line is the JSON – notes about folders without access may come before it.
            if r.ok, let line = r.output.split(separator: "\n").last,
               let report = try? JSONDecoder().decode(CleanupReport.self, from: Data(line.utf8)) {
                cleanup = report
            } else {
                cleanupError = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            cleanupBusy = false
        }
    }

    func trash(_ items: [CleanupReport.Item]) {
        guard runningCommand == nil, !items.isEmpty else { return }
        let title = items.count == 1 ? "Move \(items[0].name) to the Trash" : "Move \(items.count) files to the Trash"
        runningCommand = title
        result = nil
        Task {
            struct Answer: Decodable { let ids: [Int] }
            let r = await Shell.runAsync(Paths.cli.path, ["trash", "--as-json", "--"] + items.map(\.path))
            await refreshData()
            runningCommand = nil
            let ids = r.output.split(separator: "\n").last
                .flatMap { try? JSONDecoder().decode(Answer.self, from: Data($0.utf8)) }?.ids ?? []
            if r.ok, !ids.isEmpty {
                let left = items.count - ids.count
                result = CommandResult(
                    title: "Moved to the Trash",
                    output: (ids.count == 1 ? "1 file is in the Trash." : "\(ids.count) files are in the Trash.")
                        + (left > 0 ? " \(left) stayed – Tidywise never removes the last copy." : ""),
                    failed: false,
                    followUp: .init(title: "Undo", args: ["restore"] + ids.map(String.init), done: "Back where they were."))
            } else {
                result = CommandResult(title: title, output: r.output.trimmingCharacters(in: .whitespacesAndNewlines), failed: true)
            }
            loadCleanup()
        }
    }
}
