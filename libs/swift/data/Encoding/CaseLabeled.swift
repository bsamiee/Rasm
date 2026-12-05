// --- [TYPES] ---------------------------------------------------------------------------

package protocol CaseLabeled: Encodable {
    associatedtype RawValue = Never where RawValue == Never
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaseLabeled {
    package func encode(to encoder: any Encoder) throws { try (Mirror(reflecting: self).children.first?.label ?? String(describing: self)).encode(to: encoder) }
}
