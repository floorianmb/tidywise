import AppKit
import Foundation
import Observation
import ServiceManagement
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case home = "Home"
    case review = "Review"
    case files = "Files"
    case links = "Links"
    case cleanup = "Clean up"
    case system = "System"
    case settings = "Settings"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .home: "house"
        case .review: "checklist"
        case .files: "folder"
        case .links: "link"
        case .cleanup: "trash"
        case .system: "waveform.path.ecg"
        case .settings: "gearshape"
        }
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case folders = "Folders"
    case rules = "Rules"
    case topics = "Topics"
    case model = "AI model"
    case assistants = "Assistants"
    case general = "General"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .folders: "folder"
        case .rules: "slider.horizontal.3"
        case .topics: "square.grid.2x2"
        case .model: "cpu"
        case .assistants: "bubble.left.and.text.bubble.right"
        case .general: "gearshape"
        }
    }
}

/// The one sentence that says how things stand right now. Order = urgency.
enum Health {
    case starting, setup, paused, offline, noModel, working, needsReview, noService, ok
}

struct CommandResult: Equatable {
    let title: String
    let output: String
    let failed: Bool
    /// A way back, offered next to the message – “Sort it again” after putting a file back, for example.
    var followUp: FollowUp?

    struct FollowUp: Equatable {
        let title: String
        let args: [String]
        let done: String
    }

    /// Last line of the output without the terminal hints – enough as a summary.
    var summary: String? {
        guard var line = output.split(separator: "\n").last.map(String.init) else { return nil }
        if let r = line.range(of: "Undo: tidywise") { line = String(line[..<r.lowerBound]) }
        line = line.trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }
}

@MainActor
@Observable
final class AppState {
    // Navigation (shared by the window and the menu bar)
    /// The start page can be chosen with `open -a Tidywise --args -page Files` (handy for testing)
    var page: Page = Page(rawValue: UserDefaults.standard.string(forKey: "page") ?? "") ?? .home
    var fileTopic: String?
    /// What the Files page is searching for – the menu bar hands its search over with “Show all matches”.
    var fileSearch = ""
    var selectedFileID: FileItem.ID?
    var linkTopic: String?
    var settingsTab: SettingsTab = .folders

    // Setup
    /// Show setup again even though a configuration already exists (from Settings).
    var setupRequested = false
    var setupStep: SetupStep = .welcome
    var cliInstalled = ConfigStore.cliInstalled

    // Configuration & data
    var config = TidywiseConfig()
    /// Only after the first read is it known whether setup has already been done.
    var configLoaded = false
    /// Saves in progress – until they finish, the configuration is not overwritten from disk.
    var pendingSaves = 0
    /// “Done” in setup was pressed and the last checks before saving are running.
    var finishingSetup = false
    var saveChain: Task<Void, Never>?
    /// Every file Tidywise knows about: suggestions, sorted files and the ones that stay put. Set through
    /// `setFiles`, which also fills the lists below – views read those instead of filtering on every redraw.
    var files: [FileItem] = []
    var planned: [FileItem] = []
    var moved: [FileItem] = []
    var inbox: [FileItem] = []
    /// Files the person wants left where they are (“Leave here”, or put back).
    var kept: [FileItem] = []
    /// The sorted files, most recently moved first.
    var movedByDate: [FileItem] = []
    var links: [LinkItem] = []
    var searches: [SearchItem] = []
    var calls: [LLMCall] = []
    var meta: [String: String] = [:]
    /// Rules and new topics Tidywise can offer.
    var hints = Hints()
    /// Duplicates and old installers, as of the last look (nil: not looked yet).
    var cleanup: CleanupReport?
    var cleanupBusy = false
    var cleanupError: String?

    // Live state
    var activity: Activity?
    /// A run is in progress right now (its process exists) – checked on every beat, see `AppState+Refresh`.
    var runAlive = false
    var ollamaUp = false
    var ollamaVersion: String?
    var loadedModels: [LoadedModel] = []
    var installedModels: [InstalledModel] = []
    var download: ModelDownload?
    var downloadTask: Task<Void, Never>?
    /// Ollama is being started or installed right now.
    var ollamaBusy: String?
    /// The Python program macOS has to grant Full Disk Access to (asked from the CLI once).
    var helperPath: String?
    /// AI assistants on this Mac and whether they are connected (loaded when the settings page opens).
    var assistants: AssistantsStatus?
    var assistantBusy: String?
    var processes: [ProcessStat] = []
    var memoryUsed: Int64 = 0
    var memoryTotal: Int64 = Int64(ProcessInfo.processInfo.physicalMemory)
    var service = ServiceStatus()
    var logTail = ""

    // Commands from the app
    var runningCommand: String?
    var result: CommandResult?

    /// The one switch: off = nothing runs, the model uses no memory. Persists across restarts.
    var aiEnabled: Bool = UserDefaults.standard.object(forKey: "aiEnabled") as? Bool ?? true
    /// Currently turning off (stopping the run, unloading the model).
    var stopping = false
    /// When the app last kicked the service – if a run fails to happen, don't retry right away.
    var lastKick: Date?
    var launchAtLogin = SMAppService.mainApp.status == .enabled

    /// How often the app kicks off a run while it is open.
    var runInterval: TimeInterval { TimeInterval(max(1, config.intervalMinutes) * 60) }
    /// “every 15 minutes” / “every hour”
    var intervalText: String { Self.intervalText(minutes: config.intervalMinutes) }

    static func intervalText(minutes: Int) -> String {
        switch minutes {
        case 60: "every hour"
        case let m where m > 60 && m % 60 == 0: "every \(m / 60) hours"
        case let m: "every \(m) minutes"
        }
    }

    /// Only after the first check is it known whether Ollama is running – claim nothing until then.
    var ready = false

    // Finding things again
    /// Files that were sorted while the app was running and that the person hasn't been shown yet. Kept by
    /// file, not by time: clocks, time zones and two moves in the same second can't make one of them vanish.
    var unseenIDs = Set(UserDefaults.standard.array(forKey: "unseenMoves") as? [Int] ?? [])
    /// The rows the open menu marks as new. Showing them is what makes them seen.
    var menuNews: Set<Int> = []
    @ObservationIgnored var menuOpen = false
    /// Say so with a notification when Tidywise moves files on its own.
    var notifyMoves = UserDefaults.standard.bool(forKey: "notifyMoves")

    // Bookkeeping of the refresh loop – nothing a view depends on.
    @ObservationIgnored var started = false
    @ObservationIgnored var nap: Task<Void, Never>?
    @ObservationIgnored var wakeRequested = false
    @ObservationIgnored var lastChecked: [String: Date] = [:]
    @ObservationIgnored let probe = Probe()
    @ObservationIgnored var knownMoved: Set<Int>?
    /// The files a command of the app itself is moving right now – no news to the person. Everything else
    /// that gets sorted meanwhile is, also while that command is still waiting for a run to finish.
    @ObservationIgnored var ownMoves: Set<Int> = []
    /// How often the loop looked and how often it had to read – written to a file in test mode (`writeTestReport`).
    @ObservationIgnored var work: [String: Int] = [:]
    @ObservationIgnored var haystacks: [Int: String]?
    /// The last search inside the files – views ask for the same one several times while drawing.
    @ObservationIgnored var contentSearch: (words: [String], perWord: [Set<Int>], ranked: [Int])?

    // MARK: Derived values

    var isBusy: Bool { runAlive || runningCommand != nil }
    /// Setup replaces the main window until a configuration exists.
    var showSetup: Bool { setupRequested || (configLoaded && (!cliInstalled || !config.exists)) }
    /// Is the chosen model on disk? Ollama treats “name” and “name:latest” as the same.
    nonisolated static func modelMatches(_ a: String, _ b: String) -> Bool {
        let normalize = { (s: String) in s.contains(":") ? s : s + ":latest" }
        return normalize(a) == normalize(b)
    }

    var modelInstalled: Bool { isInstalled(config.model) }
    /// What runs the model, for sentences like “Ollama isn't running”.
    var serverName: String { config.usesOllama ? "Ollama" : "The model server" }
    func isInstalled(_ tag: String) -> Bool {
        installedModels.contains { Self.modelMatches($0.name, tag) }
    }
    /// May something that needs the AI be started right now?
    var canRunAI: Bool { aiEnabled && !stopping && !isBusy && !showSetup }
    /// Ready to invoke Ollama right now (AI on, Ollama reachable, model on disk).
    var canScan: Bool { canRunAI && ollamaUp && modelInstalled }
    var reviewCount: Int { planned.count + inbox.count }
    var movedThisWeek: Int {
        let limit = Date.now.addingTimeInterval(-7 * 24 * 3600)
        return movedByDate.prefix { ($0.movedAt ?? .distantPast) > limit }.count
    }
    /// Sorted since the person last looked – what the menu bar icon counts and the menu marks as new.
    var unseenMoves: [FileItem] { unseenIDs.isEmpty ? [] : movedByDate.filter { unseenIDs.contains($0.id) } }
    /// The number next to the menu bar icon: what is waiting for a decision plus what was sorted unseen.
    /// A file that went to the inbox unseen is one thing to look at, not two.
    var attentionCount: Int { reviewCount + unseenMoves.filter { !$0.isInInbox }.count }

    var health: Health {
        if !ready || !configLoaded { return .starting }
        if showSetup { return .setup }
        if !aiEnabled { return .paused }
        if !ollamaUp { return .offline }
        if isBusy { return .working }
        if !modelInstalled { return .noModel }
        if reviewCount > 0 { return .needsReview }
        if !service.loaded { return .noService }
        return .ok
    }

    var healthTitle: String {
        switch health {
        case .starting: "One moment …"
        case .setup: "Not set up yet"
        case .paused: "AI is off"
        case .offline: "AI not reachable"
        case .noModel: "AI model missing"
        case .working: "Sorting now"
        case .needsReview: reviewCount == 1 ? "1 file to review" : "\(reviewCount) files to review"
        case .noService: "Automation not set up"
        case .ok: "All tidy"
        }
    }

    var healthColor: Color {
        switch health {
        case .starting, .paused: .gray
        case .offline: DS.problem
        case .working, .setup: DS.accent
        case .needsReview, .noService, .noModel: DS.attention
        case .ok: DS.ok
        }
    }
    var modelLoaded: LoadedModel? { loadedModels.first { Self.modelMatches($0.name, config.model) } ?? loadedModels.first }
    var modelRAM: Int64 { processes.reduce(0) { $0 + $1.rssBytes } }
    var lastRun: Date? { Format.date(meta["agent_last_run"]) }
    /// Tokens/s of the most recent calls, oldest first (for sparklines).
    var recentTPS: [Double] { Array(calls.prefix(24).compactMap(\.tokensPerSecond).reversed()) }
    var isWorking: Bool { runAlive }

    var exitCodeText: String {
        guard let raw = service.lastExit else { return "–" }
        if raw.contains("never") { return "Never finished" }
        if let code = Int(raw.prefix { $0.isNumber || $0 == "-" }) {
            return code == 0 ? "OK" : "Error (\(raw))"
        }
        return raw
    }

    /// Next automatic run – nil when AI is off or the service is missing.
    var nextRun: Date? {
        guard aiEnabled, service.loaded else { return nil }
        guard let base = [lastRun, lastKick].compactMap({ $0 }).max() else { return .now }
        return base.addingTimeInterval(runInterval)
    }

    var nextRunText: String {
        if activity?.isAlive == true { return "running now" }
        if !aiEnabled { return "when AI is on" }
        guard let next = nextRun else { return "–" }
        return next < .now.addingTimeInterval(30) ? "any moment" : Format.relative(next)
    }
    var lastCall: LLMCall? { calls.first { $0.ok && $0.tokensPerSecond != nil } }

    var averageTokensPerSecond: Double? {
        let v = calls.prefix(30).compactMap(\.tokensPerSecond)
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }

    /// Output of the most recent background run (each run starts with a `--- YYYY-MM-DD …` line).
    private var lastLogBlock: String {
        if let range = logTail.range(of: "\n--- ", options: .backwards) {
            return String(logTail[range.upperBound...])
        }
        return logTail
    }

    /// Browsers macOS didn't let Tidywise read at the last sync (“Safari, Brave”), empty if none.
    var blockedBrowsers: String { meta["links_blocked"] ?? (chromeBlocked ? "Chrome" : "") }

    /// Blocked if the last history sync hit a permission error (older CLIs: found in the log, Chrome only).
    var chromeBlocked: Bool {
        if activity?.isAlive == true && activity?.task == "Sorting history" { return false }
        guard config.linksEnabled else { return false }
        if let blocked = meta["links_blocked"] { return !blocked.isEmpty }
        if let lastSync = Format.date(meta["chrome_last_run"]), let lastRun = lastRun, lastSync >= lastRun.addingTimeInterval(-60) {
            return false
        }
        // The run logs “Chrome history: [Errno 1] Operation not permitted: …” – other files' errors don't count.
        return lastLogBlock.split(separator: "\n").contains {
            $0.contains("Chrome history:") && $0.contains("Operation not permitted")
        }
    }

    /// macOS denied the background service access to a folder during the last run.
    var foldersBlocked: Bool {
        lastLogBlock.contains("No access to")
    }
    var accessBlocked: Bool { chromeBlocked || foldersBlocked }

    // MARK: Files

    /// Takes over what the database holds and derives the lists the views show.
    func setFiles(_ all: [FileItem]) {
        guard all != files else { return }
        files = all
        planned = all.filter { $0.status == "planned" }
        moved = all.filter { $0.status == "moved" }
        inbox = moved.filter(\.isInInbox)
        kept = all.filter { $0.status == "kept" }
        movedByDate = moved.sorted { ($0.movedAt ?? .distantPast) > ($1.movedAt ?? .distantPast) }
        haystacks = nil
        contentSearch = nil
    }

    /// “Where did it go?” Every word has to appear somewhere: in the name, the summary, the keywords, the topic,
    /// the folder the file came from – or in its text. Sorted files first (newest first), then the ones still in
    /// their folder, then files where only the text matches (best match first).
    func find(_ text: String, limit: Int = .max, sortedOnly: Bool = false) -> [FileItem] {
        let words = Self.fold(text).split(separator: " ")
        guard !words.isEmpty else { return [] }
        if haystacks == nil {
            haystacks = Dictionary(uniqueKeysWithValues: files.map { f in
                let topic = f.isInInbox ? "Inbox" : config.topicName(f.topic)
                return (f.id, Self.fold([f.name, f.summary, f.keywords, topic, f.originName].joined(separator: " ")))
            })
        }
        var hits: [FileItem] = []
        for f in movedByDate + (sortedOnly ? [] : planned + kept) {
            guard let hay = haystacks?[f.id], words.allSatisfy({ hay.contains($0) }) else { continue }
            hits.append(f)
            if hits.count == limit { return hits }
        }
        let inside = contentMatches(text.split(separator: " ").map(String.init))
        guard !inside.ranked.isEmpty, inside.perWord.count == words.count else { return hits }
        let known = Set(hits.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: moved.map { ($0.id, $0) })
        for id in inside.ranked where !known.contains(id) {
            guard let f = byID[id], let hay = haystacks?[id],
                  zip(words, inside.perWord).allSatisfy({ hay.contains($0) || $1.contains(id) }) else { continue }
            hits.append(f)
            if hits.count == limit { break }
        }
        return hits
    }

    private func contentMatches(_ words: [String]) -> (perWord: [Set<Int>], ranked: [Int]) {
        if let last = contentSearch, last.words == words { return (last.perWord, last.ranked) }
        let found = Sources.contentMatches(words)
        contentSearch = (words, found.perWord, found.ranked)
        return found
    }

    /// Lower case and without accents, so “resume” finds “Résumé”.
    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// These files were just shown to the person (or acted on by them).
    func markSeen(_ ids: Set<Int>) {
        setUnseen(unseenIDs.subtracting(ids))
    }

    func setUnseen(_ ids: Set<Int>) {
        guard ids != unseenIDs else { return }
        unseenIDs = ids
        UserDefaults.standard.set(ids.sorted(), forKey: "unseenMoves")
        showNews()  // sorted while the menu is open: it is on screen now, so it is marked now
    }

    func menuOpened() {
        menuOpen = true
        wake()
        showNews()
    }

    func menuClosed() {
        menuOpen = false
        menuNews = []
    }

    private func showNews() {
        guard menuOpen, !unseenIDs.isEmpty else { return }
        menuNews.formUnion(unseenIDs)
        markSeen(unseenIDs)
    }

    func setNotifyMoves(_ on: Bool) {
        guard on != notifyMoves else { return }
        notifyMoves = on
        UserDefaults.standard.set(on, forKey: "notifyMoves")
        guard on else { return }
        Task {
            Notifier.shared.attach(self)
            if await Notifier.shared.requestPermission() { return }
            notifyMoves = false
            UserDefaults.standard.set(false, forKey: "notifyMoves")
            result = CommandResult(title: "Notifications",
                                   output: "macOS doesn't show notifications from Tidywise. Allow them under System Settings › Notifications › Tidywise, then turn this on again.",
                                   failed: true)
        }
    }

    /// Applies a configuration that was read – including the topics' colors and symbols.
    func apply(_ cfg: TidywiseConfig) {
        guard cfg != config || TopicStyle.isEmpty else { return }
        config = cfg
        haystacks = nil  // the search knows topics by name
        TopicStyle.register(cfg.topics)
    }

    // MARK: Actions

    /// After a successful run, `summary` replaces the CLI output with one sentence for the app.
    func runCLI(_ title: String, _ args: [String], needsAI: Bool = false, followUp: CommandResult.FollowUp? = nil,
                summary: (@MainActor () -> String)? = nil) {
        guard runningCommand == nil, !needsAI || canRunAI else { return }
        runningCommand = title
        if args.first == "apply" {  // the files it names, or every open suggestion
            let named = args.dropFirst().compactMap { Int($0) }
            ownMoves = Set(named.isEmpty ? planned.map(\.id) : named)
        }
        result = nil
        Task {
            let r = await Shell.runAsync(Paths.cli.path, args)
            await refreshData()
            ownMoves = []
            runningCommand = nil
            if needsAI, !r.ok, !aiEnabled {
                result = CommandResult(title: title, output: "Cancelled – AI was turned off.", failed: false)
            } else if r.ok, let summary {
                result = CommandResult(title: title, output: summary(), failed: false, followUp: followUp)
            } else {
                result = CommandResult(title: title, output: r.output.trimmingCharacters(in: .whitespacesAndNewlines), failed: !r.ok)
            }
        }
    }

    func scan() {
        // The CLI output ends with hints for the terminal – in the app, what matters is what to do next.
        runCLI("Check for new files", ["scan", "-q"], needsAI: true) { [self] in
            switch planned.count {
            case 0: "Nothing new found."
            case 1: "1 suggestion is waiting under “Review”."
            default: "\(planned.count) suggestions are waiting under “Review”."
            }
        }
    }
    func syncLinks() { runCLI("Read browser history", ["links", "-q"], needsAI: true) }
    func openSettings(_ tab: SettingsTab) {
        settingsTab = tab
        page = .settings
    }
    func applyAll() { runCLI("Move suggestions", ["apply"]) }
    func apply(_ ids: [Int]) {
        runCLI(ids.count == 1 ? "Move file" : "Move \(ids.count) files", ["apply"] + ids.map(String.init))
    }
    func setTopic(_ file: FileItem, _ slug: String) { runCLI("\(file.name) → \(config.topicName(slug))", ["set", "\(file.id)", slug]) }
    /// Back to where it was – and it stays there: Tidywise doesn't suggest it again.
    func undo(_ file: FileItem) {
        let folder = file.originName
        runCLI("Put back \(file.name)", ["undo", "\(file.id)"],
               followUp: .init(title: "Sort it again", args: ["unkeep", "\(file.id)"], done: "\(file.name) is a suggestion again.")) {
            "\(file.name) is back in \(folder). Tidywise won't sort it again."
        }
    }

    /// The button next to a message: take back what was just done.
    func perform(_ followUp: CommandResult.FollowUp) {
        runCLI(followUp.title, followUp.args) { [self] in
            if followUp.args.first == "restore" { loadCleanup() }  // what came out of the Trash is listed again
            return followUp.done
        }
    }

    func undo(_ files: [FileItem]) {
        guard files.count != 1 else { return undo(files[0]) }
        guard !files.isEmpty else { return }
        runCLI("Put back \(files.count) files", ["undo"] + files.map { "\($0.id)" }) {
            "Back where they were. Tidywise leaves them there from now on."
        }
    }

    /// “Leave here”: the file stays in its folder and is never suggested again.
    func keep(_ file: FileItem) {
        let folder = file.originName
        runCLI("Leave \(file.name) here", ["keep", "\(file.id)"],
               followUp: .init(title: "Undo", args: ["unkeep", "\(file.id)"], done: "\(file.name) is a suggestion again.")) {
            "\(file.name) stays in \(folder). Tidywise won't ask about it again."
        }
    }

    /// Changed your mind: a file that stays put becomes a suggestion again (without asking the AI again).
    func unkeep(_ file: FileItem) {
        let unread = file.topic == nil  // kept before Tidywise ever looked at it
        runCLI("Sort \(file.name) after all", ["unkeep", "\(file.id)"]) {
            unread ? "Tidywise looks at it on its next check." : "It's back among the suggestions."
        }
    }

    /// Leave files alone by pointing at them – picked in a panel or dropped on the window. Works before
    /// Tidywise has got to them, which is the point: with “Move automatically” there is no suggestion to refuse.
    func keepFiles(at paths: [String]) {
        // The same folder can be written in more than one way (capitals, /tmp and /private/tmp, a link).
        let mine = paths.filter { path in
            let folder = (path as NSString).deletingLastPathComponent
            return config.watch.contains { Paths.isSameFolder($0, folder) }
        }
        guard !mine.isEmpty else {
            if let first = paths.first {
                result = CommandResult(title: "Leave here",
                                       output: "\((first as NSString).lastPathComponent) isn't directly in a folder Tidywise looks in – it is never touched anyway.",
                                       failed: false)
            }
            return
        }
        let what = mine.count == 1 ? (mine[0] as NSString).lastPathComponent : "\(mine.count) files"
        runCLI("Leave \(what) here", ["keep"] + mine) {
            mine.count == 1 ? "\(what) stays where it is. Tidywise won't move or read it."
                            : "\(what) stay where they are. Tidywise won't move or read them."
        }
    }

    func chooseFilesToKeep() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Leave here"
        panel.message = "Which files should stay where they are? Tidywise will never move or read them."
        panel.directoryURL = config.watch.first.map { URL(fileURLWithPath: $0) }
        if panel.runModal() == .OK { keepFiles(at: panel.urls.map(\.path)) }
    }

    // MARK: Navigation

    func showFiles(topic: String?) {
        fileTopic = topic
        page = .files
    }

    func showFile(_ file: FileItem) {
        fileTopic = nil
        selectedFileID = file.id
        page = .files
    }

    func showLinks(topic: String?) {
        linkTopic = topic
        page = .links
    }

    func runServiceNow() {
        guard canRunAI else { return }
        lastKick = .now
        Task {
            if Paths.sandboxed {
                // Test and demo data: do the run ourselves – the real background service stays out of it.
                Task.detached(priority: .utility) { Sources.appendLog(Shell.run(Paths.cli.path, ["agent"]).output) }
            } else {
                _ = await Shell.runAsync("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(Paths.serviceLabel)"])
            }
            try? await Task.sleep(for: .seconds(1))
            await refreshAll()
        }
    }

    func setAutoApply(_ on: Bool) { updateConfig { $0.autoApply = on } }

    func loadModel() {
        guard config.usesOllama else { return }
        let ollama = Ollama(baseURL: config.ollamaURL)
        let model = config.model
        runningCommand = "Load model"
        Task {
            await ollama.setKeepAlive(model: model, keepAlive: "5m")
            runningCommand = nil
            await refreshLive()
        }
    }

    func unloadModel() {
        guard config.usesOllama else { return }
        let ollama = Ollama(baseURL: config.ollamaURL)
        let model = modelLoaded?.name ?? config.model
        Task {
            await ollama.setKeepAlive(model: model, keepAlive: "0")
            await refreshLive()
        }
    }

    // MARK: AI on/off

    func setAIEnabled(_ on: Bool) {
        guard on != aiEnabled else { return }
        aiEnabled = on
        UserDefaults.standard.set(on, forKey: "aiEnabled")
        if on {
            // Check right away in case a run is due
            Task { await refreshAll(); await runIfDue() }
        } else {
            stopping = true
            Task {
                await Task.detached { Self.stopRunsAndUnload(timeout: 10) }.value
                stopping = false
                await refreshAll()
            }
        }
    }

    /// Stops any runs in progress (the service and commands from the app) and unloads the model from memory.
    /// Synchronous, so that it still completes fully when the app quits.
    nonisolated static func stopRunsAndUnload(timeout: TimeInterval) {
        if !Paths.sandboxed {  // with test data, the real service's run is none of this app's business
            _ = Shell.run("/bin/launchctl", ["kill", "SIGTERM", "gui/\(getuid())/\(Paths.serviceLabel)"])
        }
        if let a = Sources.readActivity(), a.isAlive, let pid = a.pid { kill(pid_t(pid), SIGTERM) }
        // Wait briefly until the run is gone – otherwise its last request loads the model right back in.
        let deadline = Date.now.addingTimeInterval(3)
        while Sources.readActivity()?.isAlive == true, Date.now < deadline { usleep(100_000) }

        let config = ConfigStore.last
        guard config.usesOllama else { return }  // another server manages its memory itself
        let names = Ollama.loadedModelNamesSync(baseURL: config.ollamaURL, timeout: 2)
        for name in names where Self.modelMatches(name, config.model) || names.count == 1 {
            Ollama.unloadSync(baseURL: config.ollamaURL, model: name, timeout: timeout)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        guard !Paths.sandboxed else {  // a test copy at login would run without its test settings – on the real data
            result = CommandResult(title: "Start at login", output: "Not with test data: this copy of the app would start on your real files.", failed: true)
            return
        }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            result = CommandResult(title: "Start at login", output: "macOS didn't allow that: \(error.localizedDescription)", failed: true)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if on, SMAppService.mainApp.status == .requiresApproval {
            result = CommandResult(title: "Start at login", output: "Please allow it in System Settings under “Login Items”.", failed: false)
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func openRoot() {
        guard FileManager.default.fileExists(atPath: config.rootPath) else {
            result = CommandResult(title: "Destination folder",
                                   output: "“\(Paths.short(config.rootPath))” hasn't been created yet – it appears as soon as Tidywise sorts the first file.",
                                   failed: false)
            return
        }
        NSWorkspace.shared.open(config.root)
    }
    func reveal(_ file: FileItem) {
        withFile(file) { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    func revealPath(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func open(_ file: FileItem) {
        withFile(file) { NSWorkspace.shared.open($0) }
    }

    /// Does something with the file where it is now. Renamed or moved in Finder? Then Tidywise looks where it
    /// went first – and says so if it can't be found.
    private func withFile(_ file: FileItem, _ action: @escaping @MainActor (URL) -> Void) {
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        if exists(file.currentURL) { return action(file.currentURL) }
        Task {
            if file.status == "moved" {
                _ = await Shell.runAsync(Paths.cli.path, ["locate"])
                await refreshData()
                if let now = files.first(where: { $0.id == file.id }), exists(now.currentURL) { return action(now.currentURL) }
            }
            result = CommandResult(title: file.name,
                                   output: "It isn't in “\(Paths.short(file.currentURL.deletingLastPathComponent().path))” anymore, and Tidywise can't find it – deleted, or moved to another drive.",
                                   failed: true)
        }
    }

    /// The folder with shortcuts to everything sorted lately (the CLI keeps it current).
    var recentFolder: URL { config.root.appending(path: config.folderName("recent", default: "Recent")) }
    func openRecentFolder() {
        guard FileManager.default.fileExists(atPath: recentFolder.path) else { return openRoot() }
        NSWorkspace.shared.open(recentFolder)
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyToClipboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
