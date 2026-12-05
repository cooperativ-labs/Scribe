import XCTest
import ScribeAppCore
@testable import Transcription

final class ShortTurnVoiceGateTests: XCTestCase {
    func testOnlyNewAssignmentsRequireVoiceEvidence() throws {
        let words = ["One", "two", "three", "four."].enumerated().map { index, text in
            RecognizedWord(id: "w\(index)", text: text, startMs: 1000 * index,
                           endMs: 1000 * index + 500, enclosingStartMs: 0, enclosingEndMs: 4000)
        }
        let builder = SpeakerTurnBuilder()
        let candidate = try builder.build(words: words, diarizedTurns: [
            .init(speakerID: "raw-B", startMs: 0, endMs: 4000)
        ])
        let control = try builder.build(words: words, diarizedTurns: [
            .init(speakerID: "raw-X", startMs: 0, endMs: 500)
        ])
        let windows = [
            SpeakerMarginWindow(startSeconds: 1.25, endSeconds: 2.25, margins: ["raw-B": 0.1]),
            SpeakerMarginWindow(startSeconds: 1.25, endSeconds: 1.25, margins: ["raw-B": 0.31])
        ]
        let result = ShortTurnVoiceGate.apply(to: candidate.segments, build: candidate, words: words,
            controlRows: control.segments, controlBuild: control, windows: windows)
        XCTAssertEqual(result.assignments.map(\.speakerID), ["speaker_1", "speaker_1", nil, nil])
        XCTAssertEqual(result.assignments.map(\.wordID), words.map(\.id))
        XCTAssertEqual(result.segments.map(\.text), ["One two", "three four."])
        XCTAssertEqual(result.segments.flatMap { $0.words ?? [] }.map(\.text), words.map(\.text))
        XCTAssertEqual(result.segments.map(\.effectiveSpeakerID), ["speaker_1", nil])
        XCTAssertEqual(Set(result.segments.map(\.id)), Set(result.assignments.map(\.segmentID)))
    }
}
