import Foundation
import XCTest
@testable import Assist

final class ExecutableLocatorTests: XCTestCase {
    func testKnownDirectoriesTakePrecedenceOverInheritedPath() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let knownDirectory = root.appending(path: "known")
        let inheritedDirectory = root.appending(path: "inherited path")
        let preferred = try makeTool("scribe-test-agent", in: knownDirectory)
        _ = try makeTool("scribe-test-agent", in: inheritedDirectory)
        let pathOnly = try makeTool("scribe-test-path-tool", in: inheritedDirectory)
        try FileManager.default.createDirectory(
            at: knownDirectory.appending(path: pathOnly.lastPathComponent),
            withIntermediateDirectories: false
        )

        let locator = ExecutableLocator(
            searchDirectories: [knownDirectory.path],
            environment: ["PATH": inheritedDirectory.path]
        )
        XCTAssertEqual(
            locator.locate(["scribe-test-agent", "scribe-test-path-tool"]),
            ["scribe-test-agent": preferred, "scribe-test-path-tool": pathOnly]
        )
    }

    func testLoginShellResolvesOnlyMissingExecutables() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = root.appending(path: "shell tools")
        let agent = try makeTool("scribe-test-shell-agent", in: tools)
        let latch = try makeTool("scribe-test-shell-latch", in: tools)
        let startup = """
        export PATH="$SCRIBE_TEST_TOOLS:$PATH"
        alias scribe-test-shell-alias='echo hello'
        """
        try startup.write(to: root.appending(path: ".zshenv"), atomically: true, encoding: .utf8)

        let locator = ExecutableLocator(
            searchDirectories: [],
            environment: [
                "SHELL": "/bin/zsh",
                "PATH": "/bin",
                "ZDOTDIR": root.path,
                "SCRIBE_TEST_TOOLS": tools.path,
            ]
        )
        XCTAssertEqual(
            locator.locate(["scribe-test-shell-agent", "scribe-test-shell-latch", "scribe-test-shell-alias", "scribe-test-missing"]),
            ["scribe-test-shell-agent": agent, "scribe-test-shell-latch": latch]
        )
    }

    private func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeTool(_ name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tool = directory.appending(path: name)
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        return tool
    }
}
