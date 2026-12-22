import AppKit
import SwiftUI

/// Developer aid: `Tidywise --snapshot <folder>` renders every page (light and dark, including special states)
/// as a PNG and quits. That way the interface can be checked without screen recording permission.
@MainActor
enum Snapshot {
    static let directory: URL? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }()

    /// Ends the run and leaves the app's settings as it found them: the pictures resize the window, and macOS
    /// would otherwise remember that size (and where the sidebar ended) for the next real start.
    private static func finish(_ settings: [String: Any]?) -> Never {
        if let domain = Bundle.main.bundleIdentifier {
            if let settings {
                UserDefaults.standard.setPersistentDomain(settings, forName: domain)
            } else {
                UserDefaults.standard.removePersistentDomain(forName: domain)
            }
            UserDefaults.standard.synchronize()
        }
        exit(0)
    }

    static func run(_ state: AppState) {
        guard let directory else { return }
        let settings = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
        Task { @MainActor in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            await state.refreshAll()
            guard let window = NSApp.windows.first(where: { $0.contentView != nil && $0.styleMask.contains(.titled) }) else {
                finish(settings)
                return
            }
            state.cleanup = sampleCleanup
            let real = (state.files, state.activity, state.ollamaUp, state.service)

            // `--snapshot <folder> Files Links` renders only the named pages (light) – for quick experiments.
            // “Setup” and the settings sections (“Folders”, “Topics” …) can be named the same way.
            let args = Set(CommandLine.arguments.dropFirst())
            let only = Page.allCases.filter { args.contains($0.rawValue) }
            let onlyTabs = SettingsTab.allCases.filter { args.contains($0.rawValue) }
            if !only.isEmpty || !onlyTabs.isEmpty || args.contains("Setup") || args.contains("Menu") {
                NSApp.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
                state.selectedFileID = state.movedByDate.first?.id
                // `--height 1400` shows a long page in full.
                let height = CommandLine.arguments.firstIndex(of: "--height")
                    .flatMap { CommandLine.arguments.indices.contains($0 + 1) ? Double(CommandLine.arguments[$0 + 1]) : nil } ?? 800
                window.setContentSize(NSSize(width: 1220, height: height))
                for page in only {
                    state.page = page
                    await shoot(window, directory, page.rawValue.lowercased())
                }
                window.setContentSize(NSSize(width: 1220, height: 1100))
                for tab in onlyTabs { await shootSettings(state, tab, window, directory, "") }
                if args.contains("Setup") { await shootSetup(state, window, directory, "") }
                if args.contains("Menu") { await shootMenus(state, directory, "", dark: false) }
                finish(settings)
                return
            }

            for dark in [false, true] {
                NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let suffix = dark ? "-dark" : ""
                window.setContentSize(NSSize(width: 1220, height: 800))

                state.selectedFileID = state.movedByDate.first?.id
                for page in Page.allCases {
                    state.page = page
                    await shoot(window, directory, "\(page.rawValue.lowercased())\(suffix)")
                }

                // Show long pages in full
                window.setContentSize(NSSize(width: 1220, height: 1700))
                for page in [Page.home, .review, .system] {
                    state.page = page
                    await shoot(window, directory, "\(page.rawValue.lowercased())-long\(suffix)")
                }
                window.setContentSize(NSSize(width: 1220, height: 800))

                // Special states of the Home page
                state.page = .home
                state.activity = Activity(busy: true, pid: Int(getpid()), task: "Sorting files",
                                          label: "Invoice_utilities_2026.pdf", done: 12, total: 40,
                                          started_at: ISO8601DateFormatter().string(from: .now.addingTimeInterval(-95)))
                await shoot(window, directory, "home-working\(suffix)")
                state.activity = real.1

                state.ollamaUp = false
                await shoot(window, directory, "home-offline\(suffix)")
                state.ollamaUp = real.2

                state.setFiles(real.0.filter { $0.status == "moved" && !$0.isInInbox })
                await shoot(window, directory, "home-tidy\(suffix)")
                state.page = .review
                await shoot(window, directory, "review-empty\(suffix)")
                state.setFiles(real.0)

                state.result = CommandResult(title: "Move suggestions",
                                             output: "  ~/Downloads/a.pdf  →  ~/Downloads/Tidywise/Topics/study/a.pdf\n2 file(s) moved. Undo: tidywise undo --last 2",
                                             failed: false)
                await shoot(window, directory, "review-feedback\(suffix)")
                state.result = nil

                // Model still missing / being downloaded
                state.page = .home
                let installed = state.installedModels
                state.installedModels = []
                await shoot(window, directory, "home-no-model\(suffix)")
                state.download = ModelDownload(model: state.config.model, status: "Downloading …", completed: 2_400_000_000, total: 6_100_000_000)
                await shoot(window, directory, "home-model-loading\(suffix)")
                state.page = .settings
                state.settingsTab = .model
                await shoot(window, directory, "settings-model-loading\(suffix)")
                state.download = nil
                state.installedModels = installed

                window.setContentSize(NSSize(width: 1220, height: 1100))
                for tab in SettingsTab.allCases { await shootSettings(state, tab, window, directory, suffix) }
                await shootSetup(state, window, directory, suffix)
                window.setContentSize(NSSize(width: 1220, height: 800))
                state.page = .home

                await shootMenus(state, directory, suffix, dark: dark)
            }
            finish(settings)
        }
    }

    /// The demo's files exist only in the database, so there is nothing to compare – this is made up as well.
    private static var sampleCleanup: CleanupReport {
        func item(_ name: String, _ folder: String, _ size: Int64, days: Double, topic: String? = nil) -> CleanupReport.Item {
            .init(path: "\(Paths.home.path)/\(folder)/\(name)", name: name, size: size,
                  added: Date.now.addingTimeInterval(-days * 86400).timeIntervalSince1970, sorted: topic != nil, topic: topic)
        }
        return CleanupReport(
            duplicates: [
                [item("Lease_Linden_Street.pdf", "Tidywise/Topics/personal-documents", 2_400_000, days: 50, topic: "personal-documents"),
                 item("Lease_Linden_Street (1).pdf", "Downloads", 2_400_000, days: 12),
                 item("Lease copy.pdf", "Desktop", 2_400_000, days: 3)],
                [item("Quarterly_report_Q3.pptx", "Tidywise/Topics/work", 1_100_000, days: 20, topic: "work"),
                 item("Quarterly_report_Q3 (1).pptx", "Downloads", 1_100_000, days: 19)],
            ],
            installers: [item("Blender-4.4-macos-arm64.dmg", "Tidywise/Topics/software", 318_000_000, days: 64, topic: "software"),
                         item("Printer_driver.pkg", "Downloads", 86_000_000, days: 41)],
            bytes: 409_900_000)
    }

    private static func shootSettings(_ state: AppState, _ tab: SettingsTab, _ window: NSWindow, _ directory: URL, _ suffix: String) async {
        state.page = .settings
        state.settingsTab = tab
        await shoot(window, directory, "settings-\(tab.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))\(suffix)")
    }

    private static func shootSetup(_ state: AppState, _ window: NSWindow, _ directory: URL, _ suffix: String) async {
        state.setupRequested = true
        for step in SetupStep.allCases {
            state.setupStep = step
            await shoot(window, directory, "setup-\(step.rawValue + 1)-\(step.title.lowercased().replacingOccurrences(of: " ", with: "-"))\(suffix)")
        }
        state.setupRequested = false
    }

    private static func shoot(_ window: NSWindow, _ directory: URL, _ name: String) async {
        try? await Task.sleep(for: .milliseconds(900))
        guard let view = window.contentView?.superview ?? window.contentView else { return }
        write(view, directory, name)
    }

    /// The menu in its three states: as it opens, with news since the last look, and while searching.
    private static func shootMenus(_ state: AppState, _ directory: URL, _ suffix: String, dark: Bool) async {
        await shootMenuBar(state, MenuBarView(), directory, "menu\(suffix)", dark: dark)
        let news = Set(state.movedByDate.prefix(2).map(\.id))
        await shootMenuBar(state, MenuBarView(newIDs: news, hoverID: state.movedByDate.first?.id), directory, "menu-news\(suffix)", dark: dark)
        let word = state.movedByDate.first.map { String($0.name.prefix(4)).lowercased() } ?? "a"
        let query = CommandLine.arguments.firstIndex(of: "--menu-search").flatMap { i in
            CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : nil
        } ?? word
        await shootMenuBar(state, MenuBarView(search: query), directory, "menu-search\(suffix)", dark: dark)
        await shootMenuBar(state, MenuBarView(search: "nothing like this"), directory, "menu-search-empty\(suffix)", dark: dark)
    }

    private static func shootMenuBar(_ state: AppState, _ menu: MenuBarView, _ directory: URL, _ name: String, dark: Bool) async {
        let host = NSHostingView(rootView: menu.environment(state).tint(DS.accent).background(DS.page))
        let size = host.fittingSize
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.contentView = host
        panel.orderBack(nil)
        try? await Task.sleep(for: .milliseconds(500))
        write(host, directory, name)
        panel.close()
    }

    private static func write(_ view: NSView, _ directory: URL, _ name: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: directory.appending(path: "\(name).png"))
    }
}
