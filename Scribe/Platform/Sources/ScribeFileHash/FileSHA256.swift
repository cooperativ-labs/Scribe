import CryptoKit
import Foundation

public enum FileSHA256 {
    /// Returns the lowercase digest and the number of bytes read in 1 MiB chunks.
    public static func hash(
        at url: URL,
        checkCancellation: (() throws -> Void)? = nil
    ) throws -> (digest: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var byteCount: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try checkCancellation?()
            hasher.update(data: chunk)
            byteCount += Int64(chunk.count)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), byteCount)
    }
}
