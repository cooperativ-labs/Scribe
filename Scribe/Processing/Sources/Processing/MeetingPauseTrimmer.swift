import AVFAudio
import CoreML
import FLACBridge
import Foundation
import ScribeAppCore

enum MeetingPauseTrimmer {
    private static let rate = RecordingTrimMap.sampleRate
    private static let stride = rate / 16_000
    private static let window = 4_096
    private static let context = 64
    private static let padding = rate
    static let minimumPause = 15 * rate
    private static let fadeFrames: Int64 = 240

    static func analyze(_ file: AVAudioFile, modelURL: URL) throws -> RecordingTrimMap? {
        guard file.length >= minimumPause else { return nil }
        // The bundled Silero graph accepts 256 ms plus prior audio and LSTM state.
        let model = try MLModel(contentsOf: modelURL)
        let format = file.processingFormat
        guard format.sampleRate == Double(rate), format.channelCount == 1,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(window)),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw MixdownError.invalidOutputFormat
        }
        converter.primeMethod = .none
        let audio = try MLMultiArray(shape: [1, NSNumber(value: context + window)], dataType: .float32)
        let audioData = audio.dataPointer.assumingMemoryBound(to: Float.self)
        audioData.update(repeating: 0, count: context + window)
        var hidden = try MLMultiArray(shape: [1, 128], dataType: .float32)
        var cell = try MLMultiArray(shape: [1, 128], dataType: .float32)
        hidden.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 0, count: 128)
        cell.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 0, count: 128)
        var analyzedSamples: Int64 = 0
        var buffered = 0
        var retained: [Range<Int64>] = []
        let sourceFrames = file.length
        let expectedSamples = (sourceFrames + stride - 1) / stride
        var readError: Swift.Error?

        func predict() throws {
            if buffered < window {
                let last = audioData[context + buffered - 1]
                audioData.advanced(by: context + buffered).update(repeating: last, count: window - buffered)
            }
            let probability = try autoreleasepool {
                let features = try MLDictionaryFeatureProvider(dictionary: [
                    "audio_input": audio, "hidden_state": hidden, "cell_state": cell,
                ])
                let prediction = try model.prediction(from: features)
                guard let nextHidden = prediction.featureValue(for: "new_hidden_state")?.multiArrayValue,
                      let nextCell = prediction.featureValue(for: "new_cell_state")?.multiArrayValue,
                      let score = prediction.featureValue(for: "vad_output")?.multiArrayValue?[0].floatValue,
                      score.isFinite else { throw MixdownError.invalidOutputFormat }
                hidden = nextHidden
                cell = nextCell
                return score
            }
            let start = analyzedSamples * stride
            analyzedSamples += Int64(buffered)
            let end = min(analyzedSamples * stride + padding, sourceFrames)
            if probability >= 0.50, start < sourceFrames {
                let paddedStart = max(0, start - padding)
                if let last = retained.last, paddedStart - last.upperBound < minimumPause {
                    retained[retained.count - 1] = last.lowerBound..<end
                } else {
                    retained.append(paddedStart..<end)
                }
            }
            audioData.update(from: audioData.advanced(by: window), count: context)
            buffered = 0
        }

        while true {
            output.frameLength = 0
            let inputPosition = file.framePosition
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { requested, inputStatus in
                let count = min(Int64(requested), Int64(input.frameCapacity), sourceFrames - file.framePosition)
                if count > 0 {
                    do {
                        try file.read(into: input, frameCount: AVAudioFrameCount(count))
                        if input.frameLength > 0 {
                            inputStatus.pointee = .haveData
                            return input
                        }
                    } catch { readError = error }
                }
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let readError { throw readError }
            guard status != .error, let samples = output.floatChannelData?[0] else {
                throw conversionError ?? MixdownError.invalidOutputFormat
            }
            var offset = 0
            // The converter can emit filter-tail samples after the source ends.
            // Keep the 16 kHz window clock bounded by the original PCM length.
            let usableFrames = Int(min(Int64(output.frameLength), expectedSamples - analyzedSamples - Int64(buffered)))
            while offset < usableFrames {
                let count = min(window - buffered, usableFrames - offset)
                audioData.advanced(by: context + buffered).update(from: samples.advanced(by: offset), count: count)
                offset += count
                buffered += count
                if buffered == window { try predict() }
            }
            if status == .endOfStream { break }
            if output.frameLength == 0 && file.framePosition == inputPosition {
                throw MixdownError.invalidOutputFormat
            }
        }
        if buffered > 0 { try predict() }
        guard abs(sourceFrames - analyzedSamples * stride) <= stride,
              let first = retained.first, let last = retained.last else { return nil }
        if first.lowerBound < minimumPause { retained[0] = 0..<first.upperBound }
        if sourceFrames - last.upperBound < minimumPause {
            retained[retained.count - 1] = retained[retained.count - 1].lowerBound..<sourceFrames
        }
        guard let map = RecordingTrimMap(ranges: retained), map.frameCount < sourceFrames else { return nil }
        return map
    }

    static func encode(_ file: AVAudioFile, keeping map: RecordingTrimMap?, into encoder: AACM4AEncoder) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384),
              let samples = buffer.floatChannelData?[0] else { throw MixdownError.invalidOutputFormat }
        let length = file.length
        for range in map?.ranges ?? [0..<length] {
            file.framePosition = range.lowerBound
            while file.framePosition < range.upperBound {
                let start = file.framePosition
                let requested = min(Int64(buffer.frameCapacity), range.upperBound - start)
                try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
                let count = Int64(buffer.frameLength)
                // AVAudioFile may return fewer frames than requested after seeking.
                guard count > 0, count <= requested, file.framePosition == start + count else {
                    throw MixdownError.durationMismatch(expectedFrames: requested, actualFrames: count)
                }
                if range.lowerBound > 0 && start - range.lowerBound < fadeFrames {
                    for index in 0..<min(count, fadeFrames - (start - range.lowerBound)) {
                        samples[Int(index)] *= Float(start + index - range.lowerBound) / Float(fadeFrames)
                    }
                }
                if range.upperBound < length && range.upperBound - start - count < fadeFrames {
                    for index in max(0, range.upperBound - start - fadeFrames)..<count {
                        samples[Int(index)] *= Float(range.upperBound - start - index - 1) / Float(fadeFrames)
                    }
                }
                try encoder.write(buffer)
            }
        }
    }
}
