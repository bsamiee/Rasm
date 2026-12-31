public import CoatLayout

#if HAS_RENDERING
    internal import Rendering

    // --- [OPERATIONS] ----------------------------------------------------------------------

    public func grainSizeInMillimeters(_ coat: studio_coat = .lime) -> Double? { studio_coat.parameter(\.grain.size)?.shown(Double(coat.grain.size)) }
#else
    // --- [VALUES] --------------------------------------------------------------------------

    public let limeCoat = studio_coat.lime
#endif
