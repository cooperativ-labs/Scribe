import Foundation
import ScribeAppCore

enum ShortTurnVoiceGate {
    struct Result {
        let segments: [TranscriptSegment]
        let assignments: [SpeakerTurnWordAssignment]
    }

    static func apply(record: DiarizationRecord, sourceDurationMs: Int, words: [RecognizedWord],
                      builder: SpeakerTurnBuilder, build: SpeakerTurnBuildResult, rows: [TranscriptSegment],
                      energy: SourceEnergyTimeline?) throws -> Result {
        guard let control = record.controlIntervals else {
            return Result(segments: rows, assignments: build.wordAssignments)
        }
        var baseline = record
        baseline.intervals = control
        let intervals = baseline.acousticIntervals(sourceDurationMs: sourceDurationMs)
        let controlBuild = try builder.build(words: words, diarizedTurns: intervals.map {
            DiarizedSpeakerTurn(speakerID: $0.speakerID, startMs: $0.startMs, endMs: $0.endMs, qualityScore: $0.qualityScore ?? 1)
        })
        let prior = energy.flatMap { SourceEnergyPrior(timeline: $0, intervals: intervals) }
        let controlRows = UnknownFragmentReconciler().reconcile(segments: controlBuild.segments,
            speakers: controlBuild.speakers, intervals: intervals, sourceEnergyPrior: prior)
        return apply(to: rows, build: build, words: words, controlRows: controlRows,
                     controlBuild: controlBuild, windows: record.voiceWindows ?? [])
    }

    /// Compare effective assignments by word ID, independent of how each
    /// reconstruction numbered speakers or partitioned canonical segments.
    static func apply(to rows: [TranscriptSegment], build: SpeakerTurnBuildResult, words: [RecognizedWord],
                      controlRows: [TranscriptSegment], controlBuild: SpeakerTurnBuildResult,
                      windows: [SpeakerMarginWindow]) -> Result {
        let controlUnknown = Set(controlRows.filter { $0.effectiveSpeakerID == nil }.map(\.id))
        let eligible = Set(controlBuild.wordAssignments.filter { controlUnknown.contains($0.segmentID) }.map(\.wordID))
        let wordByID = Dictionary(uniqueKeysWithValues: words.map { ($0.id, $0) })
        let assignments = Dictionary(grouping: build.wordAssignments, by: \.segmentID)
        var output: [TranscriptSegment] = []
        var replacements: [String: SpeakerTurnWordAssignment] = [:]
        for row in rows {
            guard let speaker = row.effectiveSpeakerID, let rawID = build.diarizerIDs[speaker],
                  let assigned = assignments[row.id], assigned.contains(where: { eligible.contains($0.wordID) }) else {
                output.append(row)
                continue
            }
            let source = assigned.map { wordByID[$0.wordID]! }
            let refused = source.map { word in
                eligible.contains(word.id) && !supports(rawID, word: word, windows: windows)
            }
            guard refused.contains(true) else {
                output.append(row)
                continue
            }
            var start = 0
            while start < source.count {
                var end = start + 1
                while end < source.count && refused[end] == refused[start] { end += 1 }
                let span = start..<end
                let timed = row.words.map { Array($0[span]) }
                let slice = source[span]
                let rejected = refused[start]
                let id = start == 0 ? row.id : "\(row.id)_w\(start)"
                for word in slice {
                    replacements[word.id] = SpeakerTurnWordAssignment(wordID: word.id, segmentID: id, speakerID: rejected ? nil : row.speakerID)
                }
                output.append(TranscriptSegment(
                    id: id,
                    speakerID: rejected ? nil : row.speakerID, speakerLabel: rejected ? "Unknown speaker" : row.speakerLabel,
                    startMs: slice.map { $0.startMs ?? $0.enclosingStartMs }.min()!,
                    endMs: slice.map { $0.endMs ?? $0.enclosingEndMs }.max()!,
                    text: SpeakerTurnBuilder.join(slice.map(\.text)), overlap: row.overlap, timingQuality: row.timingQuality,
                    speakerConfidence: rejected ? nil : row.speakerConfidence, words: timed,
                    attributionSource: rejected ? nil : row.attributionSource,
                    speakerInference: rejected ? nil : row.speakerInference,
                    unresolvedSpeakerEvidence: rejected ? nil : row.unresolvedSpeakerEvidence))
                start = end
            }
        }
        let sorted = output.sorted { ($0.startMs, $0.endMs, $0.id) < ($1.startMs, $1.endMs, $1.id) }
        return Result(segments: sorted, assignments: build.wordAssignments.map { replacements[$0.wordID] ?? $0 })
    }

    private static func supports(_ speaker: String, word: RecognizedWord, windows: [SpeakerMarginWindow]) -> Bool {
        guard let start = word.startMs, let end = word.endMs else { return false }
        let midpoint = (Double(start) + Double(end)) / 2000
        let margins = windows.compactMap { window in
            window.startSeconds <= midpoint && midpoint <= window.endSeconds ? window.margins[speaker] : nil
        }.sorted()
        guard !margins.isEmpty else { return false }
        let median = (margins[(margins.count - 1) / 2] + margins[margins.count / 2]) / 2
        return median >= MeetingAttributionPolicy.minimumVoiceMargin
    }
}
