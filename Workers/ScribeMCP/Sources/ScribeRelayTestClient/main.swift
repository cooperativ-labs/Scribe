import Foundation
import ScribeMCPCore

// A thin process boundary for the Node relay integration test. Production runs
// this same RelayClient inside Scribe.app, with no child process.
guard CommandLine.arguments.count == 4 else { exit(2) }
let client = RelayClient(credentials: RelayCredentialsStore(file: URL(filePath: CommandLine.arguments[3])),
                         transcriptDirectory: URL(filePath: CommandLine.arguments[2]))
let emit: @Sendable (String) -> Void = { text in
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}
do {
    try await client.link(origin: CommandLine.arguments[1])
    let running = Task {
        try await client.run(onState: emit)
    }
    let commands = AsyncStream<String> { continuation in
        DispatchQueue.global().async {
            while let line = readLine() { continuation.yield(line) }
            continuation.finish()
        }
    }
    for await command in commands {
        do {
            if command.hasPrefix("revoke ") {
                try await client.revoke(id: String(command.dropFirst("revoke ".count)))
                emit("revoked")
            } else {
                switch command {
                case "code": emit("code: \(try await client.linkCode())")
                case "grants":
                    let grants = try await client.grants().replacingOccurrences(of: "\n", with: "")
                    emit("grants: \(grants)")
                case "revoke": try await client.revoke(); emit("revoked")
                case "unlink":
                    try await client.unlink()
                    do {
                        try await running.value
                        emit("error: Polling ended without a relay unlink response.")
                    } catch let error as RelayFailure where error.status == 401 {
                        emit("unlinked: \(error.localizedDescription)")
                    }
                default: emit("error: Unknown command.")
                }
            }
        } catch { emit("error: \(error.localizedDescription)") }
    }
    running.cancel()
} catch {
    emit("error: \(error.localizedDescription)")
    exit(1)
}
