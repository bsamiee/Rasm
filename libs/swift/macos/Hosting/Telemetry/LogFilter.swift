internal import Algorithms
public import Logging
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class LogFilter: Sendable {
    @MemberwiseInit(.public) public struct Rules: Equatable, Sendable {
        public var level: Logger.Level = .info
        public var others: Logger.Level = .warning
        public var scopes: [String: Logger.Level] = [:]
    }

    private let roots: Set<Substring>
    private let state: Mutex<(rules: Rules, resolved: [String: Logger.Level])>

    public init(roots: [Any.Type], rules: Rules = .init()) {
        self.roots = Set(roots.map { root in String(reflecting: root).prefix { character in character != "." } })
        state = Mutex((rules, [:]))
    }

    public var rules: Rules {
        get { state.withLock { state in state.rules } }
        set {
            state.withLock { state in
                state.resolved = state.rules == newValue ? state.resolved : [:]
                state.rules = newValue
            }
        }
    }

    public func level(for scope: String) -> Logger.Level {
        state.withLock { state in
            switch state.resolved[scope] {
            case let resolved?: return resolved
            case nil:
                let level =
                    sequence(first: scope[...]) { name in name.lastIndex(of: ".").map { end in name[..<end] } }.firstNonNil { name in
                        state.rules.scopes[String(name)] ?? (roots.contains(name) ? state.rules.level : nil)
                    } ?? state.rules.others
                state.resolved[scope] = level
                return level
            }
        }
    }
}
