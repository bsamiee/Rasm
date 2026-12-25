internal import MemberwiseInit
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public protocol CaseResource: Sendable {
    associatedtype Request: Sendable

    static func provide(_ request: Request, to body: @Sendable (Self) async throws -> Void) async throws
}

@MemberwiseInit(.public) public struct Scoped<Resource: CaseResource>: TestTrait, SuiteTrait, TestScoping {
    @Init(.public, label: "_") private let request: Resource.Request

    public var isRecursive: Bool { true }

    public func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        try await Resource.provide(request) { resource in
            try await CaseScope.$resources.withValue(CaseScope.resources.merging([ObjectIdentifier(Resource.self): resource]) { _, inner in inner }) { try await body() }
        }
    }
}

private enum CaseScope { @TaskLocal static var resources: [ObjectIdentifier: any Sendable] = [:] }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaseResource {
    public static var current: Self {
        get throws {
            let resource = CaseScope.resources[ObjectIdentifier(Self.self)] as? Self
            return try #require(resource, "No trait of this case provides \(Self.self)", sourceLocation: Test.current?.sourceLocation ?? #Testing::sourceLocation)
        }
    }
}
