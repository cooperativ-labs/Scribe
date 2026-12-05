import AudioMetricsCore
import Foundation

/// Adapts the shared WAV codec to the harness's float audio processing pipeline.
public struct WAVAudio: Sendable {
    public let sampleRate: Int
    public let channels: [[Float]]

    public init(sampleRate: Int, channels: [[Float]]) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public var frameCount: Int { channels.first?.count ?? 0 }
    public var channelCount: Int { channels.count }

    public static func read(contentsOf url: URL) throws -> WAVAudio {
        let wav = try WAVFile.read(contentsOf: url)
        let channels = wav.channels.map { channel in channel.map(Float.init) }
        return WAVAudio(sampleRate: wav.sampleRate, channels: channels)
    }

    public func write(to url: URL) throws {
        // Keep the harness's empty-output representation as a mono file with zero frames.
        let outputChannels = channels.isEmpty ? [[]] : channels
        try WAVFile.writeFloat32(channels: outputChannels, sampleRate: sampleRate, to: url)
    }
}

public enum HarnessError: Error, CustomStringConvertible {
    case message(String)
    public var description: String { switch self { case .message(let text): return text } }
}
