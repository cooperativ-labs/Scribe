import Foundation
import Synchronization

/// Finds command-line tools from both Finder-launched and terminal-launched apps.
public struct ExecutableLocator: Sendable {
    /// Ordered install locations, with home-relative entries written as `~/…`.
    public static let searchDirectories = [
        "~/.local/bin",
        "~/.claude/local",
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "~/.bun/bin",
        "~/.cargo/bin",
        "/usr/bin",
    ]

    private let directories: [String]
    private let environment: [String: String]

    public init(
        searchDirectories: [String] = ExecutableLocator.searchDirectories,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        directories = searchDirectories
        self.environment = environment
    }

    public func locate(_ command: String) -> URL? {
        locate([command])[command]
    }

    /// Checks known directories and the inherited PATH, then runs one login
    /// shell for the commands that still need to be resolved.
    public func locate(_ commands: [String]) -> [String: URL] {
        let wanted = Set(commands.filter {
            !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains("/") &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil
        })
        let searchPath = directories + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let directories = searchPath.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
        var found: [String: URL] = [:]
        for command in wanted {
            found[command] = directories.lazy
                .map { $0.appendingPathComponent(command) }
                .first { Self.isExecutable($0.path) }
        }

        let missing = wanted.subtracting(found.keys)
        if !missing.isEmpty {
            for (command, url) in loginShellURLs(for: missing) { found[command] = url }
        }
        return found
    }

    private static func isExecutable(_ path: String) -> Bool {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && fileManager.isExecutableFile(atPath: path)
    }

    private func loginShellURLs(for commands: Set<String>) -> [String: URL] {
        let script = """
        for tool in "$@"; do
            printf '%s\\t%s\\n' "$tool" "$(command -v "$tool" 2>/dev/null)"
        done
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-lc", script, "scribe-executable-locator"] + commands.sorted()
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return [:]
        }

        // Login startup files can hang or leave a child holding stdout open.
        // Bound the caller's wait, including when Codex checks on the main thread.
        let finished = DispatchSemaphore(value: 0)
        let output = Mutex<Data?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let data = try? pipe.fileHandleForReading.readToEnd()
            process.waitUntilExit()
            output.withLock { $0 = data }
            finished.signal()
        }
        guard finished.wait(timeout: .now() + 2) == .success else {
            if process.isRunning { process.terminate() }
            return [:]
        }
        guard let data = output.withLock({ $0 }) else { return [:] }

        var resolved: [String: URL] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let command = String(parts[0]), path = String(parts[1])
            guard commands.contains(command), path.hasPrefix("/"), Self.isExecutable(path) else { continue }
            resolved[command] = URL(fileURLWithPath: path)
        }
        return resolved
    }
}
