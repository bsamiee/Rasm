public import Security

// --- [VALUES] --------------------------------------------------------------------------

extension SecCSFlags {
    public static let checkAllArchitectures = Self(rawValue: kSecCSCheckAllArchitectures)
    public static let checkNestedCode = Self(rawValue: kSecCSCheckNestedCode)
    public static let strictValidate = Self(rawValue: kSecCSStrictValidate)
    public static let standardValidation: Self = [.strictValidate, .checkAllArchitectures, .checkNestedCode]
}
