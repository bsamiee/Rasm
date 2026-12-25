internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePaths
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct InstanceEvent: Encodable, Sendable {
    struct Answer: Encodable, Sendable {
        let ref: Int
        let label: String?
    }

    @CasePathable @dynamicMemberLookup @TaggedEncodable enum Change: Sendable {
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
        case value(control: Int, kind: Control.Kind, value: AttributeValue<Int>)
        case selection(control: Int, kind: Control.Kind, evidence: Control.Evidence)
        case hidden(hidden: Bool)
        case status(status: InstanceState.Activity.Status)
        case announced(text: String, priority: Priority?)
        case reported(report: CrashReport)
        case sampled(report: URL)
        case exited(termination: InstanceState.Termination)
    }

    let instance: ProcessInstance
    let sequence: Int
    let at: Date
    let change: Change
}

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
