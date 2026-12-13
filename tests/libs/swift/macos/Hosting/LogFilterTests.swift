internal import CustomDump
internal import Hosting
internal import Logging
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

private enum Root {}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct LogFilterTests {
    @Test func givesEachScopeTheLevelOfItsNearestNamedAncestor() {
        let module = String(String(reflecting: Root.self).prefix { $0 != "." })
        let filter = LogFilter(roots: [Root.self], rules: LogFilter.Rules(level: .debug, others: .error, scopes: ["\(module).Network": .trace, "Vendor.Client": .notice]))
        let scopes = ["\(module).Network.Socket", "\(module).Network", "\(module).Disk", module, "Vendor.Client.Pool", "Vendor", "Other.Thing"]
        let expected: [Logger.Level] = [.trace, .trace, .debug, .debug, .notice, .error, .error]
        expectNoDifference(scopes.map(filter.level(for:)), expected)
    }

    @Test func resolvesAScopeAgainOnceTheRulesChange() {
        let filter = LogFilter(roots: [Root.self])
        let scope = "\(String(reflecting: Self.self)).Disk"
        let before = filter.level(for: scope)
        filter.rules = LogFilter.Rules(level: .critical)
        expectNoDifference([before, filter.level(for: scope)], [.info, .critical])
    }
}
