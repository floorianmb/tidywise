import AppKit
import Foundation

/// Keeping the picture current – without working for it when nothing changed and nobody is looking.
///
/// One loop instead of fixed timers. Every beat first asks cheaply whether anything changed (one `stat` for the
/// run's progress, one `PRAGMA data_version` for the database) and only then reads. How fast it beats depends
/// on who is watching: every second while a window or the menu is open, every ten seconds while Tidywise is
/// only an icon in the menu bar. The model server, the process list and launchd are asked only while their
/// answer is on screen – or right before a run, when it decides something.
extension AppState {
    func start() {
        guard !started else { return }
        started = true
        if notifyMoves { Notifier.shared.attach(self) }
        Updater.shared.start()
        watchWindows()
        Task {
            await refreshAll()
            while true {
                await pause()
                await beat()
            }
        }
    }

    /// Is anyone looking? The main window on screen (not covered, not on another desktop), or the menu open.
    var isOnScreen: Bool { Snapshot.directory != nil || Self.pretendOnScreen || MainWindow.isOnScreen || MenuPanel.isOpen }

    /// Test data only: act as if someone were looking, so the lively pace can be checked on a Mac whose screen
    /// is locked or asleep (where no window counts as visible, rightly).
    private static let pretendOnScreen = Paths.sandboxed && Paths.env("TIDYWISE_TEST_ON_SCREEN") != nil

    /// Memory and processes are only shown in the menu and on the System page.
    private var showsMemory: Bool { MenuPanel.isOpen || (MainWindow.isOnScreen && page == .system) }

    private func pause() async {
        if wakeRequested {
            wakeRequested = false
            return
        }
        let seconds: Double = isOnScreen ? 1 : (isBusy || download != nil || stopping ? 2 : 10)
        let task = Task { _ = try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(seconds / 4)) }
        nap = task
        await task.value
        wakeRequested = false
    }

    /// Something came on screen – look now instead of at the next slow beat.
    func wake() {
        wakeRequested = true
        nap?.cancel()
    }

    private func watchWindows() {
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSApplication.didBecomeActiveNotification]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let source = (note.object as AnyObject?).map { String(describing: type(of: $0)) } ?? "app"
                // The menu bar icon is a window too; it changes when a full-screen app hides the menu bar.
                // Nothing of ours came on screen then.
                guard !source.contains("StatusBar") else { return }
                MainActor.assumeIsolated {
                    if Paths.sandboxed { self?.work["wake \(name.rawValue) \(source)", default: 0] += 1 }
                    self?.wake()
                }
            }
        }
    }

    /// True at most once per `seconds` for each kind of check.
    private func due(_ check: String, every seconds: TimeInterval) -> Bool {
        let now = Date.now
        if let last = lastChecked[check], now.timeIntervalSince(last) < seconds { return false }
        lastChecked[check] = now
        return true
    }

    private func beat() async {
        let visible = isOnScreen
        work["beats", default: 0] += 1
        if visible { work[MenuPanel.isOpen ? "beats_menu_open" : "beats_window_visible", default: 0] += 1 }
        await refreshActivity()
        await refreshTables(force: false, links: visible)
        if visible { await refreshModelServer(force: false, memory: showsMemory) }
        await refreshSurroundings(force: false, visible: visible)
        await runIfDue()
        writeTestReport(visible: visible)
    }

    /// Test and demo data only: what the app currently believes and how much it worked for it, as a small file
    /// next to the test database. That is how a test can check the running app – that it noticed a change, and
    /// that it stays idle when there is none – without anyone looking at the screen.
    private func writeTestReport(visible: Bool) {
        guard Paths.sandboxed, Snapshot.directory == nil else { return }
        var report = work
        report["on_screen"] = visible ? 1 : 0
        report.merge(MainWindow.facts) { _, new in new }
        report["planned"] = planned.count
        report["moved"] = moved.count
        report["kept"] = kept.count
        report["unseen"] = unseenMoves.count
        report["menu_news"] = menuNews.count
        report["attention"] = attentionCount
        report["links"] = links.count
        report["run_alive"] = runAlive ? 1 : 0
        report["server_up"] = ollamaUp ? 1 : 0
        report["service_loaded"] = service.loaded ? 1 : 0
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        try? data.write(to: Paths.stateDir.appending(path: "app-report.json"), options: .atomic)
    }

    // MARK: Looking on request

    func refreshAll() async {
        await refreshData()  // settings first: they say which model server to ask
        await refreshLive()
    }

    /// The run's progress and the model server – right now, whatever the pace.
    func refreshLive() async {
        await refreshActivity()
        await refreshModelServer(force: true, memory: true)
    }

    /// Files, links, settings, service and log – right now, whatever the pace.
    func refreshData() async {
        await refreshTables(force: true, links: true)
        await refreshSurroundings(force: true, visible: true)
    }

    // MARK: The pieces

    private func refreshActivity() async {
        let act = await probe.activity()
        let alive = act?.isAlive == true
        let wasAlive = runAlive
        if act != activity { activity = act }
        if alive != runAlive { runAlive = alive }
        // As soon as a run ends, fetch what it left behind.
        if wasAlive && !alive { await refreshData() }
    }

    private func refreshTables(force: Bool, links wantLinks: Bool) async {
        if let snap = await probe.files(force: force) {
            work["file_reads", default: 0] += 1
            setFiles(snap.files)
            if snap.calls != calls { calls = snap.calls }
            if snap.meta != meta {
                if snap.meta["hints"] != meta["hints"] { hints = Hints.decode(snap.meta["hints"]) }
                meta = snap.meta
            }
            contentSearch = nil  // the text index may have grown without any file changing
            noteNewMoves()
        }
        // The link collection is the big table: only while someone can see it, and not after every single
        // page a running sort has just filed.
        guard wantLinks, force || !runAlive || due("links", every: 4) else { return }
        if let snap = await probe.links(force: force) {
            work["link_reads", default: 0] += 1
            if snap.links != links { links = snap.links }
            if snap.searches != searches { searches = snap.searches }
        }
    }

    private func refreshModelServer(force: Bool, memory: Bool) async {
        let usesOllama = config.usesOllama
        let lively = runAlive || !loadedModels.isEmpty || !ollamaUp || download != nil || ollamaBusy != nil
        if force || due("server", every: lively ? 2 : 6) {
            work["server_checks", default: 0] += 1
            let wasUp = ollamaUp
            if usesOllama {
                let ollama = Ollama(baseURL: config.ollamaURL)
                let loaded = await ollama.loadedModels()
                if (loaded != nil) != ollamaUp { ollamaUp = loaded != nil }
                if (loaded ?? []) != loadedModels { loadedModels = loaded ?? [] }
                // What is on disk changes when a model is downloaded or removed – rarely, unless one is missing.
                let waitingForModel = !modelInstalled || download != nil
                if ollamaUp, force || !wasUp || due("models", every: waitingForModel ? 3 : 30),
                   let installed = await ollama.installedModels(), installed != installedModels {
                    installedModels = installed
                }
                if ollamaUp, ollamaVersion == nil { ollamaVersion = await ollama.version() }
            } else {
                // Another server: reachable = it lists its models; which one is loaded is its business.
                let ids = await LocalServer(baseURL: config.serverURL).modelIDs()
                let installed = ids?.map { InstalledModel(name: $0, size: 0) } ?? []
                if (ids != nil) != ollamaUp { ollamaUp = ids != nil }
                if !loadedModels.isEmpty { loadedModels = [] }
                if installed != installedModels { installedModels = installed }
            }
            if !ready { ready = true }
        }
        guard force || memory else { return }
        if force || due("processes", every: lively ? 3 : 10) {
            work["process_lists", default: 0] += 1
            let procs = await Task.detached { Sources.ollamaProcesses() }.value
            if procs != processes { processes = procs }
        }
        // Rounded: the bar doesn't move for a few megabytes, and every change redraws it.
        let mem = Sources.systemMemory()
        let step: Int64 = 32 << 20
        let used = mem.used / step * step
        if used != memoryUsed { memoryUsed = used }
        if mem.total != memoryTotal { memoryTotal = mem.total }
    }

    private func refreshSurroundings(force: Bool, visible: Bool) async {
        let live = Snapshot.directory == nil
        if Backend.isBundled, live, force || due("backend", every: 60) {
            // Downloaded app: (re)write the launcher and refresh launchd if the app moved or Python changed.
            await Task.detached {
                if let python = Backend.prepareIfDue() { Backend.refreshServiceIfNeeded(python: python) }
            }.value
        }
        if force || due("service", every: visible ? (page == .system ? 4 : 15) : 300) {
            work["service_checks", default: 0] += 1
            let svc = await Task.detached { Sources.serviceStatus() }.value
            if svc != service { service = svc }
        }
        if force || (visible && due("log", every: 3)), let text = await probe.log(force: force), text != logTail {
            logTail = text
        }
        if force || due("config", every: visible ? 4 : 30) {
            let cfg = await Task.detached { ConfigStore.load() }.value
            let installed = ConfigStore.cliInstalled
            if installed != cliInstalled { cliInstalled = installed }
            if pendingSaves == 0 { apply(cfg) }
            if !configLoaded { configLoaded = true }
        }
        // Only the pages that explain Full Disk Access need the helper's path – asking means starting Python.
        if helperPath == nil, cliInstalled, visible, page == .settings || showSetup || accessBlocked {
            helperPath = await Task.detached { Sources.helperPath() }.value
        }
    }

    /// Clock: while the app is running, start a run at the configured interval.
    func runIfDue() async {
        guard Snapshot.directory == nil, ready, canRunAI, let next = nextRun, next <= .now else { return }
        if !isOnScreen {
            // In the menu bar nobody needed to know whether the AI is reachable. Now it decides something.
            guard due("due", every: 60) else { return }
            await refreshModelServer(force: true, memory: false)
        }
        guard ollamaUp, modelInstalled, canRunAI else { return }
        work["runs_started", default: 0] += 1
        runServiceNow()
    }

    /// Files that were sorted without the person doing it: they count as unseen until the menu shows them,
    /// and are worth a notification if the person asked for one. Found by comparing with the last read –
    /// whatever else the app is busy with; only the files it is moving itself right now are left out.
    private func noteNewMoves() {
        let now = Set(moved.map(\.id))
        defer { knownMoved = now }
        var unseen = unseenIDs.intersection(now)  // put back or re-sorted elsewhere: no longer news
        if let before = knownMoved {
            // Only what was moved lately – another archive put in this one's place is not a list of news.
            let limit = Date.now.addingTimeInterval(-2 * 3600)
            let fresh = movedByDate.filter {
                !before.contains($0.id) && !ownMoves.contains($0.id) && ($0.movedAt ?? .distantPast) > limit
            }
            unseen.formUnion(fresh.map(\.id))
            if notifyMoves, !fresh.isEmpty { Notifier.shared.announce(fresh, config: config) }
        }
        setUnseen(unseen)
    }
}

/// Remembers what the sources looked like at the last look, so that an unchanged file or database isn't read
/// again. An actor: the looks happen off the main thread, one after another.
actor Probe {
    private var statusStamp: Sources.FileStamp?
    private var lastActivity: Activity?
    private var logStamp: Sources.FileStamp?
    private var filesAt: Sources.DataStamp?
    private var linksAt: Sources.DataStamp?

    /// The current run's progress. The file is only read again when it was written.
    func activity() -> Activity? {
        guard let stamp = Sources.FileStamp(Paths.status) else {
            statusStamp = nil
            lastActivity = nil
            return nil
        }
        if stamp != statusStamp {
            // Caught mid-write? Then forget the stamp and look again at the next beat.
            let read = Sources.readActivity()
            statusStamp = read == nil ? nil : stamp
            if let read { lastActivity = read }
        }
        return lastActivity
    }

    /// nil = nothing was committed since the last read.
    func files(force: Bool) -> Sources.FilesSnapshot? {
        let stamp = Sources.dataStamp()
        guard force || stamp != filesAt else { return nil }
        filesAt = stamp  // taken before reading: a commit that lands meanwhile makes the next stamp differ
        return Sources.readFiles()
    }

    func links(force: Bool) -> Sources.LinksSnapshot? {
        let stamp = Sources.dataStamp()
        guard force || stamp != linksAt else { return nil }
        linksAt = stamp
        return Sources.readLinks()
    }

    /// nil = the log wasn't written to since the last read.
    func log(force: Bool) -> String? {
        let stamp = Sources.FileStamp(Paths.log)
        guard force || stamp != logStamp else { return nil }
        logStamp = stamp
        return Sources.logTail()
    }
}
