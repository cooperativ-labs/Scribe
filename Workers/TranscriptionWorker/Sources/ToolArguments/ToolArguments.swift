/// Reads `--flag value` pairs, the last occurrence of a flag winning. Returns nil
/// when an argument in flag position is not a `--` flag or has no value after it.
public func flagValues(_ arguments: [String]) -> [String: String]? {
    var values: [String: String] = [:]
    var index = 0
    while index < arguments.count {
        let flag = arguments[index]
        guard flag.hasPrefix("--"), index + 1 < arguments.count else { return nil }
        values[flag] = arguments[index + 1]
        index += 2
    }
    return values
}
