import Foundation
import ScribeAppCore

/// Uses exactly the recorder's journal reconstruction: offsets, drift and gaps.
/// Measures original tracks before mix gains/AEC; echo and double-talk abstain.
public enum SourceEnergyPreparation {
    public static func timeline(sessionDirectory: URL) throws -> SourceEnergyTimeline? {
        let manifestURL = sessionDirectory.appendingPathComponent("metadata.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: sessionDirectory.appendingPathComponent("capture/timeline.jsonl").path)
        else { return nil }
        let manifest = try RecorderSessionManifestCodec.decode(Data(contentsOf: manifestURL))
        guard manifest.processing.state == .complete else { return nil }
        let builder = try TimelineBuilder.plan(sessionDirectory: sessionDirectory)
        let trim = RecordingTrimMap(configuration: manifest.processing.configuration)
        if let trim, trim.frameCount != manifest.tracks.finalTrack?.frameCount { return nil }
        return try timeline(builder: builder, trim: trim)
    }

    static func timeline(builder: TimelineBuilder, trim: RecordingTrimMap? = nil) throws -> SourceEnergyTimeline? {
        guard let microphone = try builder.makeReader(for: .microphone),
              let system = try builder.makeReader(for: .system) else { return nil }
        let sourceFrames = max(microphone.frameCount, system.frameCount)
        let frames = trim?.frameCount ?? sourceFrames
        let ranges = trim?.ranges ?? [0..<sourceFrames]
        guard ranges.last?.upperBound ?? 0 <= sourceFrames else { return nil }
        let count = Int((frames + 4_799) / 4_800)
        func powers(_ reader: TimelineTrackReader) throws -> (sums: [Double], captured: [Int]) {
            var sums = [Double](repeating: 0, count: count)
            var captured = [Int](repeating: 0, count: count)
            var rangeIndex = 0
            var outputOffset: Int64 = 0
            while rangeIndex < ranges.count, let block = try reader.read(maxFrames: 4_800) {
                try Task.checkCancellation()
                let blockEnd = block.startFrame + Int64(block.frameCount)
                while rangeIndex < ranges.count && ranges[rangeIndex].lowerBound < blockEnd {
                    let range = ranges[rangeIndex]
                    let start = max(block.startFrame, range.lowerBound)
                    let end = min(blockEnd, range.upperBound)
                    if start < end {
                        for sourceFrame in start..<end {
                            let frame = Int(sourceFrame - block.startFrame)
                            let bin = Int((outputOffset + sourceFrame - range.lowerBound) / 4_800)
                            // Mean channel power avoids cancelling stereo channels.
                            let power = block.channels.reduce(0.0) { $0 + Double($1[frame]) * Double($1[frame]) } / Double(block.channels.count)
                            sums[bin] += power
                            if !block.isSilence { captured[bin] += 1 }
                        }
                    }
                    if blockEnd < range.upperBound { break }
                    outputOffset += range.upperBound - range.lowerBound
                    rangeIndex += 1
                }
            }
            return (sums, captured)
        }
        let mic = try powers(microphone), sys = try powers(system)
        return SourceEnergyTimeline(windows: (0..<count).map { index in
            let n = Int(min(4_800, frames - Int64(index * 4_800)))
            return .init(startMs: index * 100, endMs: Int((min(frames, Int64((index + 1) * 4_800)) * 1_000 + 47_999) / 48_000),
                         microphonePower: mic.sums[index] / Double(n), systemPower: sys.sums[index] / Double(n),
                         bothTracksPresent: mic.captured[index] == n && sys.captured[index] == n)
        })
    }
}
