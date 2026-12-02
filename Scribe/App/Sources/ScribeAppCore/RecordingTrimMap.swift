import Foundation

/// Retained ranges on the recorder's continuous 48 kHz capture timeline.
public struct RecordingTrimMap: Sendable, Equatable {
    public static let preferenceKey = "removeLongPauses"
    public static let sampleRate: Int64 = 48_000
    private static let rangesKey = "retainedRecordingFrames"

    public let ranges: [Range<Int64>]

    public init?(ranges: [Range<Int64>]) {
        guard !ranges.isEmpty else { return nil }
        var previousEnd: Int64 = 0
        for range in ranges {
            guard !range.isEmpty, range.lowerBound >= previousEnd else { return nil }
            previousEnd = range.upperBound
        }
        self.ranges = ranges
    }

    public init?(configuration: [String: ManifestJSONValue]) {
        guard case let .array(values) = configuration[Self.rangesKey] else { return nil }
        var ranges: [Range<Int64>] = []
        for value in values {
            guard case let .array(bounds) = value, bounds.count == 2,
                  case let .number(start) = bounds[0], case let .number(end) = bounds[1],
                  let lower = Int64(exactly: start), let upper = Int64(exactly: end), lower < upper else { return nil }
            ranges.append(lower..<upper)
        }
        self.init(ranges: ranges)
    }

    public func record(in configuration: inout [String: ManifestJSONValue]) {
        configuration[Self.rangesKey] = .array(ranges.map { range in
            .array([.number(Double(range.lowerBound)), .number(Double(range.upperBound))])
        })
    }

    public static func clear(from configuration: inout [String: ManifestJSONValue]) {
        configuration.removeValue(forKey: rangesKey)
    }

    public var frameCount: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    /// A note inside a removed pause moves to the join, or to the nearest end.
    public func outputMilliseconds(forCaptureMilliseconds milliseconds: Int) -> Int {
        let frame = min(Int64(max(0, milliseconds)), Int64.max / 48) * 48
        var outputFrame: Int64 = 0
        for range in ranges {
            if frame < range.lowerBound { break }
            outputFrame += min(frame, range.upperBound) - range.lowerBound
            if frame < range.upperBound { break }
        }
        return Int(outputFrame / 48)
    }
}
