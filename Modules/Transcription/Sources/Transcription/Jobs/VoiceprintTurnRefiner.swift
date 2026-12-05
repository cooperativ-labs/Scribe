import Foundation
import ScribeAppCore
import Speakers

/// Relabels exclusive VBx turns before the normal word attribution pass. It
/// never extends a turn, edits the overlap track, or invents a local speaker.
struct VoiceprintTurnRefiner {
    static let version = "voiceprint-turn-refinement/1"

    struct Result {
        var diarization: DiarizationRecord
        var assignments: [String: Speakers.SpeakerIdentityAssignment]
        var changedCount = 0
    }

    let matcher: Speakers.SpeakerIdentityMatcher

    func refine(
        diarization: DiarizationRecord,
        embeddings: [WorkerSpeakerEmbeddingRecord],
        centroids: [Speakers.SpeakerIdentityAssignment],
        library: SpeakerLibrarySnapshot,
        participants: Set<UUID>,
        preserveSpeakerCount: Bool
    ) throws -> Result {
        var result = Result(diarization: diarization, assignments: Dictionary(
            centroids.map { ($0.recordingSpeakerID, $0) }, uniquingKeysWith: { first, _ in first }
        ))
        guard !library.matchingEligibleProfiles.isEmpty else { return result }

        let turns = diarization.intervals
        var windowsByTurn: [Int: [Window]] = [:]
        for embedding in embeddings {
            for window in embedding.turnEmbeddings ?? [] where turns.indices.contains(window.intervalIndex) {
                let turn = turns[window.intervalIndex]
                guard !turn.overlapsAnotherSpeaker,
                      window.startSeconds.isFinite, window.endSeconds.isFinite,
                      turn.startSeconds <= window.startSeconds, window.endSeconds <= turn.endSeconds,
                      window.endSeconds - window.startSeconds >= 1 else { continue }
                windowsByTurn[window.intervalIndex, default: []].append(Window(
                    start: window.startSeconds, end: window.endSeconds,
                    excerpt: embedding.excerpt(
                        id: "turn-\(window.intervalIndex)-\(window.startSeconds)-\(window.endSeconds)",
                        vector: window.vector
                    )
                ))
            }
        }

        var confirmed: [Int: UUID] = [:]
        var anchors: [UUID: [String]] = [:]
        let turnMatcher = Speakers.SpeakerIdentityMatcher(configuration: .init(
            automaticThreshold: matcher.configuration.automaticThreshold,
            suggestionThreshold: matcher.configuration.suggestionThreshold,
            minimumMargin: matcher.configuration.minimumMargin,
            minimumConsistentExcerpts: 1
        ))
        for index in windowsByTurn.keys.sorted() {
            try Task.checkCancellation()
            let turn = turns[index]
            guard let person = confirm(
                speakerID: turn.speakerID, windows: windowsByTurn[index]!,
                duration: turn.endSeconds - turn.startSeconds,
                matcher: turnMatcher, library: library, participants: participants
            ) else { continue }
            confirmed[index] = person
            if matchedProfile(result.assignments[turn.speakerID]) == person,
               !anchors[person, default: []].contains(turn.speakerID) {
                anchors[person, default: []].append(turn.speakerID)
            }
        }

        guard !anchors.isEmpty else { return result }
        let overlapping = overlappingClusters(in: turns)
        let speechByCluster = turns.reduce(into: [String: Double]()) { seconds, turn in
            seconds[turn.speakerID, default: 0] += turn.endSeconds - turn.startSeconds
        }
        let unambiguousAnchors = anchors.compactMapValues { clusters -> [String]? in
            guard clusters.allSatisfy({ overlapping[$0, default: []].isDisjoint(with: clusters) }) else { return nil }
            // Keep the main track as the destination even when the first
            // confirmed excerpt happens to come from a small split track.
            return clusters.sorted {
                let left = speechByCluster[$0, default: 0]
                let right = speechByCluster[$1, default: 0]
                return left == right ? $0 < $1 : left > right
            }
        }
        var replacements: [Int: String] = [:]
        var outgoing: [String: Int] = [:]
        for (index, person) in confirmed {
            let source = turns[index].speakerID
            let isSplit = matchedProfile(result.assignments[source]) == person
            let destination = unambiguousAnchors[person]?.first {
                !isSplit || !overlapping[source, default: []].contains($0)
            }
            guard let destination, destination != source else { continue }
            replacements[index] = destination
            outgoing[source, default: 0] += 1
        }
        let counts = preserveSpeakerCount ? Dictionary(grouping: turns, by: \.speakerID).mapValues(\.count) : [:]
        // Keep explicit exact-count requests intact. Abstain on the entire
        // removal of such clusters instead of arbitrarily leaving one turn.
        for (index, destination) in replacements {
            let turn = turns[index]
            if preserveSpeakerCount, outgoing[turn.speakerID] == counts[turn.speakerID] { continue }
            result.diarization.intervals[index] = .init(
                speakerID: destination, startSeconds: turn.startSeconds, endSeconds: turn.endSeconds,
                qualityScore: turn.qualityScore, overlapsAnotherSpeaker: turn.overlapsAnotherSpeaker
            )
            result.changedCount += 1
            if let original = result.assignments[turn.speakerID]?.person?.profileID,
               anchors[original]?.contains(turn.speakerID) != true {
                // A moved turn may have dominated the old centroid. It no
                // longer supports naming the unresolved remainder.
                result.assignments.removeValue(forKey: turn.speakerID)
            }
        }
        return result
    }

    private struct Window {
        let start: Double
        let end: Double
        let excerpt: SpeakerEmbeddingExcerpt
    }

    private func confirm(
        speakerID: String, windows: [Window], duration: Double,
        matcher: Speakers.SpeakerIdentityMatcher, library: SpeakerLibrarySnapshot, participants: Set<UUID>
    ) -> UUID? {
        let ordered = windows.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        guard let first = ordered.first, let last = ordered.last,
              let earliestEnd = ordered.map(\.end).min(), last.start >= earliestEnd else { return nil }

        // Require broad coverage and unanimous matching. Repeated predictions
        // over overlapping audio cannot supply the two independent excerpts.
        var covered = first.end - first.start
        var end = first.end
        for window in ordered.dropFirst() where window.end > end {
            covered += window.end - max(end, window.start)
            end = window.end
        }
        guard covered >= 0.70 * duration else { return nil }

        var profile: UUID?
        for window in ordered {
            let assignment = matcher.match(
                RecordingLocalSpeaker(speakerID: speakerID, excerpts: [window.excerpt]),
                against: library, participantProfileIDs: participants
            )
            guard let candidate = matchedProfile(assignment), profile == nil || profile == candidate else { return nil }
            profile = candidate
        }
        return profile
    }

    private func matchedProfile(_ assignment: Speakers.SpeakerIdentityAssignment?) -> UUID? {
        guard assignment?.outcome == .matched else { return nil }
        return assignment?.person?.profileID
    }

    private func overlappingClusters(in turns: [DiarizationRecord.Interval]) -> [String: Set<String>] {
        var active: [DiarizationRecord.Interval] = []
        var conflicts: [String: Set<String>] = [:]
        for turn in turns.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            active.removeAll { $0.endSeconds <= turn.startSeconds }
            for other in active where other.speakerID != turn.speakerID {
                conflicts[turn.speakerID, default: []].insert(other.speakerID)
                conflicts[other.speakerID, default: []].insert(turn.speakerID)
            }
            active.append(turn)
        }
        return conflicts
    }
}
