internal import Algorithms
public import CasePaths
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputRegion: String, CaseIterable, Codable, Sendable {
    case titleBar
    case dock
    case menuBar
    case notch
    case content
}

@DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct InputContext: Hashable, Sendable {
    public var application: String?
    public var device: UUID?
    public var profile: UUID?
    public var inputSource: String?
    public var window: String?
    public var present: Set<UUID> = []
    public var hour: Int?
    public var variables: [String: Int] = [:]
    public var region: InputRegion?
    public var fingers = 0
    public var display: UInt32?
    public var buttons: Set<MouseButton> = []
    public var changed = false
}

@CasePathable @dynamicMemberLookup public indirect enum InputCondition: Codable, Hashable, Sendable {
    case all([Self])
    case any([Self])
    case not(Self)
    case application(String)
    case device(UUID)
    case profile(UUID)
    case inputSource(String)
    case window(String)
    case present(UUID)
    case hour(ClosedRange<Int>)
    case variable(String, Int)
    case region(InputRegion)
    case fingers(Int)
    case display(UInt32)
    case button(MouseButton)
    case changed

    public var leaves: some Sequence<InputCondition> {
        leafNodes(of: self) { condition in
            switch condition {
            case .all(let children), .any(let children): children
            case .not(let child): [child]
            default: nil
            }
        }
    }

    public var applications: Set<String> { Set(leaves.lazy.compactMap(Self.allCasePaths.application.extract(from:))) }

    public func matches(_ context: InputContext) -> Bool {
        switch self {
        case .all(let conditions): conditions.allSatisfy { $0.matches(context) }
        case .any(let conditions): conditions.contains { $0.matches(context) }
        case .not(let condition): !condition.matches(context)
        case .application(let id): id == context.application
        case .device(let id): id == context.device
        case .profile(let id): id == context.profile
        case .inputSource(let id): id == context.inputSource
        case .window(let title): context.window?.localizedStandardContains(title) == true
        case .present(let id): context.present.contains(id)
        case .hour(let hours): context.hour.map(hours.contains) == true
        case .variable(let name, let value): context.variables[name, default: 0] == value
        case .region(let region): region == context.region
        case .fingers(let count): count == context.fingers
        case .display(let id): id == context.display
        case .button(let button): context.buttons.contains(button)
        case .changed: context.changed
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func leafNodes<Node>(of root: Node, children: @escaping (Node) -> [Node]?) -> some Sequence<Node> {
    sequence(state: [root]) { stack -> Node?? in
        stack.popLast().map { node in
            switch children(node) {
            case let branch?:
                stack.append(contentsOf: branch.reversed())
                return nil
            case nil: return node
            }
        }
    }.compacted()
}
