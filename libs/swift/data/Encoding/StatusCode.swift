package import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

package protocol StatusCode {
    var name: String { get }
}

extension StatusCode {
    package static func constant(of status: OSStatus) -> String {
        let stated: Any? = NSError.userInfoValueProvider(forDomain: NSOSStatusErrorDomain)?(NSError(domain: NSOSStatusErrorDomain, code: Int(status)), NSDebugDescriptionErrorKey)
        return (stated as? String)?.split(separator: ":", maxSplits: 1).first.map { constant in constant.trimmingCharacters(in: .whitespaces) } ?? String(status)
    }
}
