public import Security

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SecCSFlags {
    public static let allowNetworkAccess = Self(rawValue: kSecCSAllowNetworkAccess)
    public static let basicValidateOnly = Self(rawValue: kSecCSBasicValidateOnly)
    public static let checkAllArchitectures = Self(rawValue: kSecCSCheckAllArchitectures)
    public static let checkGatekeeperArchitectures = Self(rawValue: kSecCSCheckGatekeeperArchitectures)
    public static let checkNestedCode = Self(rawValue: kSecCSCheckNestedCode)
    public static let fastExecutableValidation = Self(rawValue: kSecCSFastExecutableValidation)
    public static let restrictSymlinks = Self(rawValue: kSecCSRestrictSymlinks)
    public static let singleThreaded = Self(rawValue: kSecCSSingleThreaded)
    public static let strictValidate = Self(rawValue: kSecCSStrictValidate)
    public static let standardValidation: Self = [.strictValidate, .checkAllArchitectures, .checkNestedCode]
}
