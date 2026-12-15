import Foundation

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    /// As with the CLI, state and configuration can be redirected through environment variables – for tests and demo data.
    static let stateDir = env("TIDYWISE_STATE_DIR") ?? home.appending(path: "Library/Application Support/tidywise")
    static let database = stateDir.appending(path: "tidywise.sqlite")
    static let status = stateDir.appending(path: "status.json")
    static let config = env("TIDYWISE_CONFIG") ?? home.appending(path: ".config/tidywise/config.toml")
    /// State and settings are redirected (tests, demo data). Then the app leaves the real background service
    /// alone: it never starts, stops or reinstalls it, and runs `tidywise agent` itself instead.
    static let sandboxed = env("TIDYWISE_STATE_DIR") != nil && env("TIDYWISE_CONFIG") != nil
    /// Only one of the two is redirected: the other half would be the real one – test runs on the real
    /// folders, or test files among the real state. The app doesn't start like that.
    static var halfRedirected: String? {
        guard (env("TIDYWISE_STATE_DIR") != nil) != (env("TIDYWISE_CONFIG") != nil) else { return nil }
        return "Tidywise: set both TIDYWISE_CONFIG and TIDYWISE_STATE_DIR, or neither. With only one, test data and real data would mix."
    }
    static let log = sandboxed ? stateDir.appending(path: "agent.log") : home.appending(path: "Library/Logs/tidywise/agent.log")
    /// The `tidywise` program (see `Backend` for where it lives).
    static var cli: URL { Backend.cli }
    /// The app writes its process id here while it is open – the MCP server only answers while it exists.
    static let appPID = stateDir.appending(path: "app.pid")
    static let serviceLabel = "local.tidywise.agent"
    static let plist = home.appending(path: "Library/LaunchAgents/\(serviceLabel).plist")

    static func env(_ key: String) -> URL? {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
    }

    /// The folder as it is named in Finder: “Downloads”, “Desktop” …
    static func folderName(ofFolder path: String) -> String {
        switch path {
        case home.appending(path: "Downloads").path: return "Downloads"
        case home.appending(path: "Documents").path: return "Documents"
        case home.appending(path: "Desktop").path: return "Desktop"
        case home.path: return "Home folder"
        default: return FileManager.default.displayName(atPath: path)
        }
    }

    /// One folder, however it is written: capitals on a disk that ignores them, /tmp and /private/tmp, a link.
    static func isSameFolder(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        func identity(_ path: String) -> NSObjectProtocol? {
            (try? URL(fileURLWithPath: path).resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceIdentifierKey]))?
                .fileResourceIdentifier as? NSObjectProtocol
        }
        guard let x = identity(a), let y = identity(b) else { return false }
        return x.isEqual(y)
    }

    /// A file's folder as it is named in Finder.
    static func folderName(of filePath: String) -> String {
        folderName(ofFolder: URL(fileURLWithPath: filePath).deletingLastPathComponent().path)
    }

    static func short(_ path: String) -> String {
        path == home.path || path.hasPrefix(home.path + "/") ? "~" + path.dropFirst(home.path.count) : path
    }
}
