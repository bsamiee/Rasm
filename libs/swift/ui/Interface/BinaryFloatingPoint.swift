// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint {
    var nonnegativeFinite: Self? { isFinite && self >= 0 ? self : nil }
    var positiveFinite: Self? { isFinite && self > 0 ? self : nil }
}
