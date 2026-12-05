package import Logging

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Logger.MetadataValue.StringInterpolation {
    package mutating func appendInterpolation(_ value: some Any, privacy: LogPrivacy) {
        appendInterpolation(value) { attributes in attributes[LogPrivacy.self] = privacy }
    }
}
