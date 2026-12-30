import Foundation
import ScribeAppCore

/// Writes the canonical schema as the JSON export document.
///
/// The document is the validated canonical transcript itself: schema-required nullable fields are
/// emitted as explicit `null`, optional word timing and subtitle-cue mappings appear only when the
/// revision carries them, and speaker labels come from the revision's snapshot table. Key order is
/// the schema's declaration order and dictionary-backed objects are key-sorted, so two exports of
/// one revision are byte-identical.
///
/// A meeting with notes gets one more top-level member after `warnings`: `notes`, an array of
/// `{ id, text, offset_ms, draft_id }` with `offset_ms` null for an untimed note. It is not a
/// canonical field (the canonical schema allows additional top-level members), so a reader of the
/// canonical transcript decodes the document unchanged and ignores it. Without notes the member is
/// absent and the document is the canonical transcript exactly.
public enum TranscriptJSONExporter {
    public static func export(_ transcript: CanonicalTranscript, notes: [TranscriptExportNote] = []) throws -> String {
        String(decoding: try data(transcript, notes: notes), as: UTF8.self)
    }

    public static func data(_ transcript: CanonicalTranscript, notes: [TranscriptExportNote] = []) throws -> Data {
        try TranscriptExporter.validate(transcript)
        guard case .object(var members) = document(for: transcript) else { preconditionFailure("A transcript document is an object") }
        let exported = TranscriptExportNote.exportable(notes)
        if !exported.isEmpty {
            members.append(.init("notes", .array(exported.map(note))))
        }
        return try ExportJSONWriter.data(.object(members))
    }

    private static func note(_ note: TranscriptExportNote) -> ExportJSON {
        .object([
            .init("id", .string(note.id.uuidString.lowercased())),
            .init("text", .string(note.exportedText)),
            .init("offset_ms", note.offsetMs.map(ExportJSON.integer) ?? .null),
            .init("draft_id", .string(note.draftID.uuidString.lowercased())),
        ])
    }

    private static func document(for transcript: CanonicalTranscript) -> ExportJSON {
        let labels = TranscriptSpeakerLabels(transcript)
        var members: [ExportJSON.Member] = [
            .init("schema_version", .integer(transcript.schemaVersion)),
            .init("transcript_id", .string(transcript.transcriptID)),
            .init("revision", .integer(transcript.revision)),
        ]
        if let title = transcript.title {
            members.append(.init("title", .string(title)))
        }
        members += [
            .init("status", .string(transcript.status.rawValue)),
            .init("created_at", .string(transcript.createdAt)),
            .init("source", source(transcript.source)),
            .init("language", .string(transcript.language)),
            .init("language_source", .string(transcript.languageSource.rawValue)),
            .init("timestamp_unit", .string(transcript.timestampUnit.rawValue)),
            .init("timestamp_origin", .string(transcript.timestampOrigin.rawValue)),
            .init("speakers", .array(transcript.speakers.map(speaker))),
            .init("segments", .array(transcript.segments.map { segment($0, label: labels.label(for: $0)) })),
        ]
        if let mappings = transcript.subtitleCueMappings {
            members.append(.init("subtitle_cue_mappings", .array(mappings.map(cueMapping))))
        }
        members.append(.init("processing_options", .sortedObject(transcript.processingOptions.mapValues { ExportJSON($0) })))
        members.append(.init("engine_revisions", .sortedObject(transcript.engineRevisions.mapValues(ExportJSON.string))))
        members.append(.init("warnings", .array(transcript.warnings.map(warning))))
        return .object(members)
    }

    private static func source(_ source: TranscriptSource) -> ExportJSON {
        .object([
            .init("filename", .string(source.filename)),
            .init("duration_ms", .integer(source.durationMs)),
            .init("checksum", .string(source.checksum)),
        ])
    }

    private static func speaker(_ speaker: TranscriptSpeaker) -> ExportJSON {
        .object([
            .init("id", .string(speaker.id)),
            .init("profile_id", speaker.profileID.map(ExportJSON.string) ?? .null),
            .init("identity_assignment", .string(speaker.identityAssignment.rawValue)),
            .init("label_snapshot", .string(speaker.labelSnapshot)),
        ])
    }

    private static func segment(_ segment: TranscriptSegment, label: String) -> ExportJSON {
        var members: [ExportJSON.Member] = [
            .init("id", .string(segment.id)),
            .init("speaker_id", segment.speakerID.map(ExportJSON.string) ?? .null),
            .init("speaker_label", .string(label)),
            .init("start_ms", .integer(segment.startMs)),
            .init("end_ms", .integer(segment.endMs)),
            .init("text", .string(segment.text)),
            .init("overlap", .boolean(segment.overlap)),
            .init("timing_quality", .string(segment.timingQuality.rawValue)),
            .init("speaker_confidence", segment.speakerConfidence.map(ExportJSON.double) ?? .null),
        ]
        if let words = segment.words {
            members.append(.init("words", .array(words.map(word))))
        }
        return .object(members)
    }

    private static func word(_ word: TimedWord) -> ExportJSON {
        .object([
            .init("text", .string(word.text)),
            .init("start_ms", .integer(word.startMs)),
            .init("end_ms", .integer(word.endMs)),
        ])
    }

    private static func cueMapping(_ mapping: SubtitleCueMapping) -> ExportJSON {
        .object([
            .init("cue_id", .string(mapping.cueID)),
            .init("parent_segment_id", .string(mapping.parentSegmentID)),
            .init("start_ms", .integer(mapping.startMs)),
            .init("end_ms", .integer(mapping.endMs)),
        ])
    }

    private static func warning(_ warning: TranscriptWarning) -> ExportJSON {
        var members: [ExportJSON.Member] = [
            .init("code", .string(warning.code)),
            .init("message", .string(warning.message)),
        ]
        if let segmentID = warning.segmentID {
            members.append(.init("segment_id", .string(segmentID)))
        }
        return .object(members)
    }
}
