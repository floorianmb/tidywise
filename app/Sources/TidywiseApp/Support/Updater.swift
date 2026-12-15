import AppKit
import CryptoKit
import Foundation

/// Looks once a day whether a newer Tidywise has been released and, if so, says so in a small window.
///
/// The only thing sent is the question to GitHub which release is the newest – nothing about the person, their
/// files or their settings. Settings › General turns it off.
///
/// - **Downloaded app** (curl installer, Homebrew, zip): “Update now” downloads the new app, checks it, swaps it
///   in at the same place and opens it again. Settings, archive and the background service stay as they are.
/// - **Built from source**: Tidywise can't rebuild itself, so the window shows the two commands that do it.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    struct Release: Equatable {
        let version: String
        let notes: String
        let page: URL
        let download: URL?
        /// SHA-256 of the download as GitHub reports it (hex), if it does.
        let sha256: String?
    }

    enum Phase: Equatable {
        case idle, checking, upToDate, downloading, installing
        case failed(String)
    }

    /// The newest release, if it is newer than this app.
    private(set) var available: Release?
    private(set) var phase: Phase = .idle
    private(set) var lastChecked = UserDefaults.standard.object(forKey: Keys.checkedAt) as? Date
    var enabled = UserDefaults.standard.object(forKey: Keys.enabled) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Keys.enabled) }
    }

    private enum Keys {
        static let enabled = "checkForUpdates"
        static let checkedAt = "updateCheckedAt"
        static let skipped = "skippedVersion"
    }

    static let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    /// Test data only: ask another address (a local file or server) instead of GitHub.
    private static let endpoint = (Paths.sandboxed ? ProcessInfo.processInfo.environment["TIDYWISE_UPDATE_URL"]
        .flatMap(URL.init(string:)) : nil)
        ?? URL(string: "https://api.github.com/repos/floorianmb/tidywise/releases/latest")!

    /// Only a real app bundle asks – not tests, `swift run` or the screenshot mode.
    private var canCheck: Bool { Bundle.main.bundleIdentifier != nil && Snapshot.directory == nil }
    private var started = false
    private var presenting = false

    // MARK: Checking

    func start() {
        guard canCheck, !started else { return }
        started = true
        Task {
            try? await Task.sleep(for: .seconds(15))  // let the app settle first
            while true {
                if enabled, isDue { await check(manual: false) }
                try? await Task.sleep(for: .seconds(3600), tolerance: .seconds(600))
            }
        }
    }

    private var isDue: Bool { lastChecked.map { Date.now.timeIntervalSince($0) > 24 * 3600 } ?? true }

    /// `manual`: asked for in Settings – then “up to date” and errors are shown, and a skipped version is offered again.
    func check(manual: Bool) async {
        guard canCheck, phase != .checking, phase != .downloading, phase != .installing else { return }
        phase = .checking
        do {
            let release = try await fetchLatest()
            lastChecked = .now
            UserDefaults.standard.set(lastChecked, forKey: Keys.checkedAt)
            guard Self.isNewer(release.version, than: Self.currentVersion) else {
                available = nil
                phase = manual ? .upToDate : .idle
                return
            }
            available = release
            phase = .idle
            if manual || UserDefaults.standard.string(forKey: Keys.skipped) != release.version { present() }
        } catch {
            phase = manual ? .failed("Couldn't reach GitHub: \(error.localizedDescription)") : .idle
        }
    }

    private func fetchLatest() async throws -> Release {
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Tidywise/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw UpdateError("GitHub answered with status \(http.statusCode).")
        }
        return try Self.parse(data)
    }

    struct UpdateError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Reads GitHub's answer for the latest release. The download is the asset called `Tidywise.zip`.
    static func parse(_ data: Data) throws -> Release {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let digest: String?
        }
        struct Answer: Decodable {
            let tag_name: String
            let body: String?
            let html_url: URL
            let assets: [Asset]?
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        let version = answer.tag_name.hasPrefix("v") ? String(answer.tag_name.dropFirst()) : answer.tag_name
        let zip = answer.assets?.first { $0.name == "Tidywise.zip" }
        let sha = zip?.digest.flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)).lowercased() : nil }
        return Release(version: version, notes: answer.body ?? "", page: answer.html_url,
                       download: zip?.browser_download_url, sha256: sha)
    }

    /// Compares dotted version numbers: 0.10.0 is newer than 0.9.3, 1.0 equals 1.0.0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] { v.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: The window

    /// Downloaded app in a folder this user may write to: it can replace itself.
    private var canReplaceItself: Bool {
        Backend.isBundled && FileManager.default.isWritableFile(atPath: Bundle.main.bundleURL.deletingLastPathComponent().path)
    }

    /// Built from source: the project folder, found through `~/.local/bin/tidywise` → `<project>/.venv/bin/tidywise`.
    private var sourceFolder: String? {
        guard !Backend.isBundled else { return nil }
        let link = Paths.home.appending(path: ".local/bin/tidywise")
        let target = link.resolvingSymlinksInPath()
        guard target != link else { return nil }
        let project = target.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: project.appending(path: "install.sh").path) ? project.path : nil
    }

    private var sourceCommand: String {
        let folder = sourceFolder.map { "cd '\($0.replacingOccurrences(of: "'", with: "'\\''"))' && " } ?? ""
        return folder + "git pull && ./install.sh"
    }

    func present() {
        guard let release = available, !presenting else { return }
        presenting = true
        defer { presenting = false }
        let selfUpdate = canReplaceItself && release.download != nil

        let alert = NSAlert()
        alert.messageText = "Tidywise \(release.version) is available"
        if selfUpdate {
            alert.informativeText = "You have \(Self.currentVersion). Updating takes a few seconds: Tidywise closes, swaps in the new version and opens again. Your settings, your archive and the background service stay as they are."
            alert.addButton(withTitle: "Update Now")
        } else if Backend.isBundled {
            alert.informativeText = "You have \(Self.currentVersion). Tidywise can't replace itself in this folder – download the new version from the release page and move it to Applications."
            alert.addButton(withTitle: "Open Release Page")
        } else {
            alert.informativeText = "You have \(Self.currentVersion). You built Tidywise from source – update it in the terminal:\n\n\(sourceCommand)"
            alert.addButton(withTitle: "Copy Command")
        }
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        if !release.notes.isEmpty { alert.accessoryView = Self.notesView(release.notes) }

        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            UserDefaults.standard.removeObject(forKey: Keys.skipped)
            if selfUpdate {
                Task { await install(release) }
            } else if Backend.isBundled {
                NSWorkspace.shared.open(release.page)
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sourceCommand, forType: .string)
            }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Keys.skipped)
        default:
            break
        }
    }

    /// What's new, from the release notes – scrollable, so long notes don't make a giant window.
    private static func notesView(_ notes: String) -> NSView {
        let lines = notes.split(separator: "\n").count
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: min(170, max(48, CGFloat(lines) * 17 + 16))))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.autoresizingMask = [.width]
        let plain = notes.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var l = String(line)
                while l.hasPrefix("#") { l.removeFirst() }
                if l.hasPrefix("- ") || l.hasPrefix("* ") { l = "• " + l.dropFirst(2) }
                return l.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                    .trimmingCharacters(in: .whitespaces)
            }
            .joined(separator: "\n")
        text.string = plain
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        scroll.documentView = text
        return scroll
    }

    // MARK: Installing

    /// Downloads, checks and swaps in the new app, then quits; a small script waits for Tidywise to close,
    /// moves the new app into place (putting the old one back if that fails) and opens it.
    func install(_ release: Release) async {
        guard let url = release.download else { return }
        phase = .downloading
        do {
            let work = FileManager.default.temporaryDirectory.appending(path: "tidywise-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let (file, response) = try await URLSession.shared.download(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw UpdateError("The download failed (status \(http.statusCode)).")
            }
            let zip = work.appending(path: "Tidywise.zip")
            try FileManager.default.moveItem(at: file, to: zip)
            if let expected = release.sha256 {
                let actual = try await Task.detached { try Self.sha256(of: zip) }.value
                guard actual == expected else { throw UpdateError("The download is damaged (checksum doesn't match).") }
            }

            phase = .installing
            let unpacked = work.appending(path: "new")
            let unzip = await Shell.runAsync("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
            guard unzip.ok else { throw UpdateError("Couldn't unpack the download: \(unzip.output)") }
            let newApp = unpacked.appending(path: "Tidywise.app")
            let info = Bundle(url: newApp)?.infoDictionary
            guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                  info?["CFBundleShortVersionString"] as? String == release.version else {
                throw UpdateError("The download isn't Tidywise \(release.version).")
            }
            let verify = await Shell.runAsync("/usr/bin/codesign", ["--verify", "--deep", newApp.path])
            guard verify.ok else { throw UpdateError("The downloaded app doesn't pass the signature check.") }
            _ = await Shell.runAsync("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])

            try launchSwap(newApp: newApp, work: work)
            NSApp.terminate(nil)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    nonisolated private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func launchSwap(newApp: URL, work: URL) throws {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let current = Bundle.main.bundleURL.path
        let backup = work.appending(path: "previous.app").path
        let script = """
        #!/bin/zsh
        # Written by Tidywise to install an update. Waits for the app to close, then swaps it.
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        if mv \(q(current)) \(q(backup)) && mv \(q(newApp.path)) \(q(current)); then
          open \(q(current))
        else
          [[ -e \(q(current)) ]] || mv \(q(backup)) \(q(current))
          open \(q(current))
        fi
        sleep 5
        rm -rf \(q(work.path))
        """
        let file = work.appending(path: "swap.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [file.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
