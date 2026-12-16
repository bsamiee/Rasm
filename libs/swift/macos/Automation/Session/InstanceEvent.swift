internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePaths
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Hosting
internal import OrderedCollections
internal import Processes
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum WindowNotification: String, CaseIterable, Encodable, Sendable {
    case created
    case destroyed
    case moved
    case resized
    case reordered
    case levelChanged
    case shown
    case hidden
    case addedToSpace
    case removedFromSpace
    case activeSpaceChanged
    case appUnresponsive
    case appResponsive
    case secureInputEnabled
    case secureInputDisabled

    static let windowed: Set<Self> = [.created, .destroyed, .moved, .resized, .reordered, .shown, .hidden, .addedToSpace, .removedFromSpace]

    var serverNotification: WindowServerNotification? {
        switch self {
        case .created: .windowCreated
        case .destroyed: .windowDestroyed
        case .moved: .windowMoved
        case .resized: .windowResized
        case .reordered: .windowReordered
        case .shown: .windowShown
        case .hidden: .windowHidden
        case .addedToSpace: .windowAddedToSpace
        case .removedFromSpace: .windowRemovedFromSpace
        case .activeSpaceChanged: .activeSpaceChanged
        case .appUnresponsive: .applicationUnresponsive
        case .appResponsive: .applicationResponsive
        case .secureInputEnabled: .secureInputEnabled
        case .secureInputDisabled: .secureInputDisabled
        case .levelChanged: nil
        }
    }

    static func parse(_ event: WindowServerEvent) -> (notification: Self, window: CGWindowID?, owner: pid_t?)? {
        switch event {
        case .windowCreated(let wid): (.created, wid, nil)
        case .windowDestroyed(let wid): (.destroyed, wid, nil)
        case .windowMoved(let wid): (.moved, wid, nil)
        case .windowResized(let wid): (.resized, wid, nil)
        case .windowReordered(let wid): (.reordered, wid, nil)
        case .windowShown(let wid): (.shown, wid, nil)
        case .windowHidden(let wid): (.hidden, wid, nil)
        case .windowAddedToSpace(_, let wid): (.addedToSpace, wid, nil)
        case .windowRemovedFromSpace(_, let wid): (.removedFromSpace, wid, nil)
        case .activeSpaceChanged: (.activeSpaceChanged, nil, nil)
        case .applicationUnresponsive(let pid): (.appUnresponsive, nil, pid)
        case .applicationResponsive(let pid): (.appResponsive, nil, pid)
        case .secureInputChanged(let enabled): (enabled ? .secureInputEnabled : .secureInputDisabled, nil, nil)
        case .windowTitleChanged, .missionControlChanged, .frontmostApplicationChanged: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct InstanceEvent: Encodable, Sendable {
    // --- [TYPES]

    struct Answer: Encodable, Sendable {
        let ref: Int
        let label: String?
    }

    @CasePathable @TaggedEncodable enum Change: Sendable {
        enum Priority: String, Encodable, Sendable {
            case low
            case medium
            case high

            static func level(_ raw: Int) -> Self? {
                switch AXPriority(rawValue: raw) {
                case .low: .low
                case .medium: .medium
                case .high: .high
                case .some, nil: nil
                }
            }
        }

        case started(identifier: String?, name: String?, url: URL?)
        case opened(container: Int, kind: Container.Kind, title: String?, text: [String], buttons: [Answer])
        case closed(container: Int, kind: Container.Kind, title: String?, front: String?)
        case prompting(
            container: Int, kind: Container.Kind, title: String?, text: [String], answers: [Answer], default: Int?, cancel: Int?, close: Int?, secure: Answer?,
            activation: ApplicationSession.ActivationState?)
        case consenting(granted: Bool?)
        case focused(control: Int, kind: Control.Kind)
        case value(control: Int, kind: Control.Kind, value: AttributeValue)
        case selection(control: Int, kind: Control.Kind, evidence: Control.Evidence)
        case title(control: Int)
        case expanded(control: Int)
        case moved(container: Int, kind: Container.Kind, frame: CGRect)
        case window(change: WindowNotification, window: InstanceState.Window)
        case frontmost(active: Bool)
        case hidden(hidden: Bool)
        case status(status: InstanceState.Activity.Status)
        case announced(text: String, priority: Priority?)
        case reported(report: CrashReport)
        case sampled(report: URL)
        case exited(termination: InstanceState.Termination)
    }

    // --- [PROPERTIES]

    let instance: ProcessInstance
    let sequence: Int
    let at: Date
    let change: Change

    var isPushed: Bool {
        switch change {
        case .title, .expanded, .moved, .window, .frontmost: false
        case .started, .opened, .closed, .prompting, .consenting, .focused, .value, .selection, .hidden, .status, .announced, .reported, .sampled, .exited: true
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InstanceEvent.Change {
    init(opened container: Container, active: Bool, secure: InstanceEvent.Answer? = nil) {
        let controls: [Int: Control] = container.controls.keyed(by: \.ref)
        let chrome = Set(container.windowButtons ?? [])
        let pressed: [Int] = container.controls.filter { control in control.role == .button && !chrome.contains(control.ref) }.map(\.ref)
        let answers: [InstanceEvent.Answer] = OrderedSet([container.default, container.cancel].compactMap(\.self) + pressed).map { ref in
            InstanceEvent.Answer(ref: ref, label: controls[ref]?.label?.text)
        }
        let text: [String] = container.text + container.controls.filter { control in control.kind == .label }.compactMap { control in control.label?.text ?? control.value?.text }
        self =
            container.prompting
            ? .prompting(
                container: container.ref, kind: container.kind, title: container.title, text: text, answers: answers, default: container.default, cancel: container.cancel, close: container.close,
                secure: secure, activation: secure.map { _ in active ? ApplicationSession.ActivationState.foreground : .background })
            : .opened(container: container.ref, kind: container.kind, title: container.title, text: text, buttons: answers)
    }
}
