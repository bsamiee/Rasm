// --- [TYPES] ---------------------------------------------------------------------------

package protocol CaseTagged: Encodable {
    associatedtype RawValue = Never where RawValue == Never
}

// --- [MODELS] --------------------------------------------------------------------------

struct CodingField: CodingKey {
    static let tag = Self(stringValue: "_tag")

    let stringValue: String
    let intValue: Int? = nil

    init(stringValue: String) { self.stringValue = stringValue }

    init?(intValue _: Int) { nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaseTagged {
    package func encode(to encoder: any Encoder) throws {
        let held: Mirror.Child? = Mirror(reflecting: self).children.first
        let refused = { (value: Any) in
            EncodingError.invalidValue(value, EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "\(Self.self) case \(self) holds no Encodable value"))
        }
        var fields = encoder.container(keyedBy: CodingField.self)
        try fields.encode(held?.label ?? String(describing: self), forKey: .tag)
        guard let held else { return }
        let payload = Mirror(reflecting: held.value)
        guard payload.displayStyle == .tuple else {
            guard let value = held.value as? any Encodable else { throw refused(held.value) }
            try value.encode(to: encoder)
            return
        }
        for child in payload.children {
            let wrapped = Mirror(reflecting: child.value)
            let unwrapped: (value: Any, mirror: Mirror)? =
                if wrapped.displayStyle == .optional {
                    wrapped.children.first.map { inner in (inner.value, Mirror(reflecting: inner.value)) }
                } else {
                    (child.value, wrapped)
                }
            guard let (present, inner) = unwrapped else { continue }
            guard let value = present as? any Encodable else { throw refused(present) }
            switch (child.label, inner.displayStyle) {
                case (let label?, _) where !label.isEmpty && !label.hasPrefix("."):
                    try fields.encode(value, forKey: CodingField(stringValue: label))
                case (_, .struct), (_, .class):
                    try value.encode(to: encoder)
                default:
                    throw refused(present)
            }
        }
    }
}
