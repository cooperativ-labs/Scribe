import Foundation
import ScribeAppCore

public enum TranscriptImportFormat: String, CaseIterable, Identifiable, Sendable {
    case fireflies
    case gong

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .fireflies: "Fireflies"
        case .gong: "Gong"
        }
    }

    var pasteInstructions: String {
        switch self {
        case .fireflies: "Paste turns such as Speaker (01:35): Text. You can also use HH:MM:SS timestamps."
        case .gong: "Paste the Gong text export, or paste turns with a header like 1:35 | Speaker and the text on the next line."
        }
    }
}

public struct PastedTranscriptImportError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Pasted formats supply turn starts. Mark derived end times as estimates.
public enum PastedTranscriptParser {
    public static func parse(_ text: String, format: TranscriptImportFormat, title: String, now: Date = Date()) throws -> CanonicalTranscript {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw PastedTranscriptImportError(message: "Enter a transcript title.") }
        let timestamp = #"(?<time>[0-9]{1,6}:[0-9]{2}(?::[0-9]{2})?)"#
        let pattern = switch format {
        case .fireflies: #"^(?<speaker>.+?)\s+\("# + timestamp + #"\):\s*(?<body>.*)$"#
        case .gong: "^" + timestamp + #"\s*\|\s*(?<speaker>.*)$"#
        }
        let header = try NSRegularExpression(pattern: pattern)
        let gongHeaderPrefix = try NSRegularExpression(pattern: #"^[+-]?[0-9][^\s|]*\s*\|"#)
        let content = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        let lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let firstTurnLine: Int
        if format == .gong {
            // A full Gong export can include a title and participant list before the Transcript heading.
            let preamble = lines.prefix { line in
                gongHeaderPrefix.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil
            }
            firstTurnLine = preamble.lastIndex(of: "Transcript").map { $0 + 1 } ?? 0
        } else {
            firstTurnLine = 0
        }

        var turns: [(name: String, start: Int, text: String)] = []
        for index in lines.indices.dropFirst(firstTurnLine) {
            let line = lines[index]
            if line.isEmpty { continue }
            let range = NSRange(line.startIndex..., in: line)
            if let match = header.firstMatch(in: line, range: range) {
                func field(_ name: String) -> String {
                    Range(match.range(withName: name), in: line).map { String(line[$0]) } ?? ""
                }
                let parts = field("time").split(separator: ":").compactMap { Int($0) }
                guard parts.dropFirst().allSatisfy({ $0 < 60 }) else {
                    throw PastedTranscriptImportError(message: "Invalid timestamp on line \(index + 1). Use MM:SS or HH:MM:SS.")
                }
                let start = parts.reduce(0) { $0 * 60 + $1 } * 1_000
                guard turns.last.map({ start >= $0.start }) ?? true else {
                    throw PastedTranscriptImportError(message: "Timestamps must be in order (line \(index + 1)).")
                }
                let body = format == .fireflies ? field("body") : ""
                turns.append((field("speaker").trimmingCharacters(in: .whitespaces), start, body))
            } else {
                // Refuse a malformed turn header instead of silently assigning it
                // to the preceding speaker. Plain wrapped text stays with its turn.
                let looksLikeHeader = switch format {
                case .fireflies: line.contains("):")
                case .gong: gongHeaderPrefix.firstMatch(in: line, range: range) != nil
                }
                guard let lastTurn = turns.indices.last, !looksLikeHeader else {
                    throw PastedTranscriptImportError(
                        message: "Unrecognized \(format.displayName) turn on line \(index + 1). \(format.pasteInstructions)"
                    )
                }
                if format == .gong && turns[lastTurn].text.isEmpty {
                    turns[lastTurn].text = line
                } else {
                    turns[lastTurn].text += "\n" + line
                }
            }
        }
        guard !turns.isEmpty else {
            throw PastedTranscriptImportError(message: "Paste a \(format.displayName) transcript to import.")
        }
        guard turns.allSatisfy({ !$0.name.isEmpty && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PastedTranscriptImportError(message: "Every turn needs a speaker and text.")
        }
        var speakers: [TranscriptSpeaker] = []
        var ids: [String: String] = [:]
        for turn in turns where ids[turn.name] == nil {
            let id = "speaker_\(speakers.count + 1)"
            ids[turn.name] = id
            speakers.append(TranscriptSpeaker(id: id, identityAssignment: .unmatched, labelSnapshot: turn.name))
        }
        let segments = turns.enumerated().map { index, turn in
            TranscriptSegment(
                id: String(format: "segment_%06d", index + 1), speakerID: ids[turn.name], speakerLabel: turn.name,
                startMs: turn.start, endMs: index + 1 < turns.count ? max(turn.start + 1, turns[index + 1].start) : turn.start + 1_000,
                text: turn.text, overlap: false, timingQuality: .segmentOnly
            )
        }
        let transcript = CanonicalTranscript(
            transcriptID: UUID().uuidString, revision: 1, title: title, status: .completeWithWarnings,
            createdAt: ISO8601DateFormatter().string(from: now),
            source: TranscriptSource(filename: "\(format.displayName) transcript.txt", durationMs: segments.map(\.endMs).max()!,
                                     checksum: FileContentHash.sha256(of: Data(text.utf8))),
            language: "und", languageSource: .unknown, speakers: speakers, segments: segments,
            processingOptions: ["import_format": .string(format.rawValue)],
            warnings: [TranscriptWarning(code: "import_estimated_timing", message: "Imported from \(format.displayName) without audio. Turn end times and duration are estimated; the last turn is assigned one second.")]
        )
        try CanonicalTranscriptValidator.validate(transcript)
        return transcript
    }
}

public protocol PastedTranscriptImporting: Sendable {
    func importTranscript(_ text: String, format: TranscriptImportFormat, title: String) throws -> TranscriptReviewFile
}

public struct StoredPastedTranscriptImporter: PastedTranscriptImporting {
    public let store: TranscriptStore
    public init(store: TranscriptStore) { self.store = store }

    public func importTranscript(_ text: String, format: TranscriptImportFormat, title: String) throws -> TranscriptReviewFile {
        let transcript = try PastedTranscriptParser.parse(text, format: format, title: title)
        let runID = UUID()
        let meeting = store.storeDirectoryURL.appending(path: SourceSnapshotService.meetingDirectoryPrefix + runID.uuidString)
        let staging = store.storeDirectoryURL.appending(path: ".import-\(runID.uuidString)")
        let runDirectory = meeting.appending(path: "runs/\(runID.uuidString)")
        let stagedRun = staging.appending(path: "runs/\(runID.uuidString)")
        let manager = FileManager.default
        try manager.createDirectory(at: stagedRun, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        // This absent audio path deliberately uses the existing no-audio gates.
        let audioURL = meeting.appending(path: "source.m4a")
        let importProfile = "import:\(format.rawValue)"
        let job = TranscriptionJob(
            runID: runID, request: TranscriptionRequest(sourceURL: audioURL, modelProfileID: importProfile, title: transcript.title),
            sourceSnapshotURL: audioURL, runDirectoryURL: runDirectory,
            sourceFingerprint: transcript.source.checksum, modelFingerprint: importProfile,
            configurationFingerprint: "\(importProfile):1", state: .complete
        )
        let writer = AtomicReplaceFileWriter()
        try writer.write(try TranscriptionJobCodec.encode(job), to: stagedRun.appending(path: "job.json"))
        try writer.write(try CanonicalTranscriptCodec.encode(transcript), to: stagedRun.appending(path: TranscriptRunArtifact.canonicalTranscript))
        try writer.write(Data(text.utf8), to: staging.appending(path: "imported-\(format.rawValue).txt"))
        try manager.moveItem(at: staging, to: meeting)
        return TranscriptReviewFile(StoredTranscriptRun(job: job, transcript: transcript))
    }
}
