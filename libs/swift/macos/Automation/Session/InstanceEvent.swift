public import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePaths
internal import Encoding
public import Foundation
internal import OrderedCollections
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public struct InstanceEvent: Encodable, Sendable {
    public struct Answer: Encodable, Sendable {
        public let ref: Int
        public let label: String?
    }

    @CasePathable @dynamicMemberLookup @TaggedEncodable public enum Change: Sendable {
        public enum Priority: String, Encodable, Sendable {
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

    public let instance: ProcessInstance
    public let sequence: Int
    public let at: Date
    public let change: Change
}

extension InstanceEvent.Change {
    init(opened container: Container, active: Bool, secure: InstanceEvent.Answer? = nil) {
        let controls: [Int: Control] = container.controls.keyed(by: \.ref)
        let chrome = Set(container.windowButtons ?? [])
        let pressed = container.controls.lazy.filter { $0.role == .button && !chrome.contains($0.ref) }.map(\.ref)
        let buttons = chain([container.default, container.cancel].compactMap(\.self), pressed)
        let answers = OrderedSet(buttons).map { ref in InstanceEvent.Answer(ref: ref, label: controls[ref]?.label?.text) }
        let text = container.text + container.controls.lazy.filter { $0.kind == .label }.compactMap { $0.label?.text ?? $0.value?.text }
        self =
            container.prompting
            ? .prompting(
                container: container.ref, kind: container.kind, title: container.title, text: text, answers: answers, default: container.default, cancel: container.cancel, close: container.close,
                secure: secure, activation: secure.map { _ in active ? .foreground : .background })
            : .opened(container: container.ref, kind: container.kind, title: container.title, text: text, buttons: answers)
    }
}
