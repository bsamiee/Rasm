internal import MemberwiseInit
internal import Synchronization
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public protocol CaseResource: Sendable {
    associatedtype Request: Sendable

    static func provide(_ request: Request, to body: @Sendable (Self) async throws -> Void) async throws
}

extension CaseResource {
    public static var current: Self { get throws { try #require(held, "No trait of this case provides \(Self.self)", sourceLocation: Test.current?.sourceLocation ?? #Testing::sourceLocation) } }
    static var held: Self? { CaseScope.resources[ObjectIdentifier(Self.self)]?() as? Self }
}

@MemberwiseInit(.public) public struct Scoped<Resource: CaseResource>: TestTrait, SuiteTrait, TestScoping {
    @Init(.public, label: "_") private let request: Resource.Request

    public var isRecursive: Bool { true }

    public func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        try await Resource.provide(request) { resource in
            let binding = Mutex<Resource?>(resource)
            defer { _ = binding.withLock { $0.take() } }
            let resources = CaseScope.resources.merging([ObjectIdentifier(Resource.self): { binding.withLock(\.self) }]) { _, inner in inner }
            try await CaseScope.$resources.withValue(resources) { try await body() }
        }
    }
}

private enum CaseScope { @TaskLocal static var resources: [ObjectIdentifier: @Sendable () -> (any CaseResource)?] = [:] }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    func get(sourceLocation: SourceLocation = #Testing::sourceLocation, after cleanup: () async throws -> Void) async throws -> Success {
        do { try await withTaskCancellationShield(operation: cleanup) } catch {
            switch self {
            case .success: throw error
            case .failure: Issue.record(error, "Case cleanup failed", sourceLocation: sourceLocation)
            }
        }
        return try get()
    }
}
