// --- [TYPES] ---------------------------------------------------------------------------

@attached(member, names: arbitrary) @attached(extension, conformances: OptionSet, Hashable, Sendable) public macro OptionSet<RawType: FixedWidthInteger>() =
    #externalMacro(module: "EncodingMacros", type: "OptionSetMacro")
