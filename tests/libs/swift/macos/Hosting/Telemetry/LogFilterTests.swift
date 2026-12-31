internal import CustomDump
internal import Hosting
internal import Logging
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct LogFilterTests {
    @Test func givesEachScopeTheLevelOfItsNearestNamedAncestorAndForgetsItOnceTheRulesChange() {
        let module = String(String(reflecting: Self.self).prefix { character in character != "." })
        let filter = LogFilter(roots: [Self.self], rules: .init(level: .debug, others: .error, scopes: ["\(module).Network": .trace, "Vendor.Client": .notice]))
        let scopes = ["\(module).Network.Socket", "\(module).Network", "\(module).Disk", module, "Vendor.Client.Pool", "Vendor", "Other.Thing"]
        expectNoDifference(scopes.map(filter.level(for:)), [.trace, .trace, .debug, .debug, .notice, .error, .error])
        filter.rules = .init(level: .critical, others: .info)
        expectNoDifference(scopes.map(filter.level(for:)), [.critical, .critical, .critical, .critical, .info, .info, .info])
    }
}
