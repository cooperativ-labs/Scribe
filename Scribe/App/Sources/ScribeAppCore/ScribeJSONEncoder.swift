import Foundation

public extension JSONEncoder {
    /// A fresh encoder for indented, sorted JSON with Foundation's default date encoding.
    static var scribePrettySorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    /// The persisted manifest format, with ISO 8601 dates.
    static var scribeManifest: JSONEncoder {
        let encoder = scribePrettySorted
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
