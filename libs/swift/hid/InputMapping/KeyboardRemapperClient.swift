internal import Algorithms
internal import Concurrency
internal import CoreHID
public import Foundation
public import Keyboard
public import Observation

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    @MainActor @Observable public final class Client<Action: Hashable & Codable & Sendable> {
        public enum Event: Sendable {
            case ready(build: String)
            case revoked
            case paused
            case disabled
            case failed(Reply.Failure)
            case senders(Set<UInt64>)
            case variable(String, VariableValue?)
            case sticky(Set<Modifier>)
            case progress(Duration)
            case performed(InputRouter<Action>.Decision, delivered: [InputRouter<Action>.Emission], sent: Duration)
        }

        private let connection: Connection
        private let router: InputRouter<Action>
        private let secure: @MainActor () -> Bool
        private let receive: @MainActor (Event) -> Void
        private let failure: @MainActor (LinkError) -> Void
        private var ready = false
        private var plan: Plan?
        private var published: Plan??
        private var capture: UUID?
        private var supported: Set<Trigger> = []
        private var forwarded: Set<PhysicalEvent.Source> = []
        private var held: [UUID: (device: UUID?, output: TriggerBinding<Action>.Output)] = [:]
        private var outputs: [UUID: TriggerBinding<Action>.Output] = [:]

        public private(set) var opened: Set<UUID> = []
        public private(set) var unavailable: Set<UUID> = []
        public private(set) var virtualDeviceID: UInt64?
        public var connected: Bool { virtualDeviceID != nil && !opened.isEmpty }

        public init(
            machService: String, serverRequirement: String, capacity: Int, router: InputRouter<Action>, secure: @escaping @MainActor () -> Bool, receive: @escaping @MainActor (Event) -> Void,
            onFailure: @escaping @MainActor (LinkError) -> Void
        ) {
            connection = Connection(machService: machService, serverRequirement: serverRequirement, capacity: capacity)
            (self.router, self.secure, self.receive, failure) = (router, secure, receive, onFailure)
        }

        public func run() async throws(any Error) {
            defer { invalidate() }
            try await connection.replies.prefix { _ in !Task.isCancelled }.forEach { self.handle($0) }
        }

        public func invalidate() {
            ready = false
            connection.invalidate()
            retire()
        }

        public func configure(_ rules: Rules<Action>, devices: [Device], pointers: [Device] = [], options: Options, context: RuleContext, at time: Duration) {
            let next = Plan(rules: rules.local, forwarded: rules.forwarded, keyboards: devices, pointers: pointers, options: options)
            let machine = next.unattended
            published = published == .some(machine) || send(.publish(machine)) ? .some(machine) : nil
            configure(next, rules: rules, context: context, at: time)
        }

        private func configure(_ next: Plan, rules: Rules<Action>, context: RuleContext, at time: Duration) {
            let secured = secure()
            var active = next
            (active.session, active.forwarded) = secured ? (.secured, []) : (.attended, next.forwarded)
            capture = secured ? nil : capture
            let revoked: Set<UUID> = secured && plan?.session == .attended ? opened : []
            revoked.forEach(cancel)
            unavailable.removeAll()
            outputs = rules.outputs
            plan = active
            send(.configure(active, context: context, at: time, recording: capture))
        }

        @discardableResult public func send(_ request: Request) -> Bool {
            switch request {
            case .pause:
                plan = nil
                return transmit(request)
            case .disable:
                published = nil
                plan = nil
                return ready && transmit(request)
            case .publish, .configure: return ready && transmit(request)
            case .activate, .context, .progress, .resolve, .perform, .record: return ready && plan != nil && transmit(request)
            }
        }

        private func transmit(_ request: Request) -> Bool {
            do throws(LinkError) {
                try connection.send(request)
                return true
            } catch {
                invalidate()
                failure(error)
                return false
            }
        }

        public func record(_ enabled: Bool) {
            capture = enabled && !secure() ? UUID() : nil
            send(.record(capture))
        }

        public func resolve(_ decision: InputRouter<Action>.Decision) {
            let event = decision.event
            let press = PhysicalEvent.Source(event)
            switch event.edge {
            case .change, .pulse: return
            case _ where decision.isVirtual || !forwarded.contains(press): return
            case .up where decision.route != .deferInput, .cancel:
                forwarded.remove(press)
                send(.resolve(press, edge: event.edge, route: decision.route))
            case .down, .up: send(.resolve(press, edge: event.edge, route: decision.route))
            }
        }

        public func perform(_ output: TriggerBinding<Output>.Output, edge: PhysicalEvent.Edge, press: UUID, for event: PhysicalEvent) -> Bool {
            let usages: [HIDUsage] = output.action.usages + output.flags.usages
            let keys: [Trigger] = usages.filter { $0.usage != 0 }.map { usage in Trigger(usage) }
            let isReachable: Bool =
                switch (output.action, edge) {
                case (.deferred, _), (.variable, _): false
                case (_, .up), (_, .cancel): true
                case (_, .down), (_, .pulse), (_, .change): supported.isSuperset(of: keys)
                }
            return connected && isReachable && send(.perform(.init(output: output, edge: edge, press: press, trigger: event.trigger), for: event))
        }

        private func cancel(_ device: UUID) {
            forwarded = forwarded.filter { $0.device != device }
            held = held.filter { $0.value.device != device }
            router.cancel(device: device)
        }

        private func retire() {
            opened.forEach(cancel)
            (virtualDeviceID, supported, opened) = (nil, [], [])
            receive(.senders([]))
        }

        private func handle(_ reply: Reply) {
            switch reply {
            case .ready(let build):
                ready = true
                receive(.ready(build: build))
            case .revoked: receive(.revoked)
            case .paused: receive(.paused)
            case .disabled: receive(.disabled)
            case .retired: retire()
            case .failed(.storage):
                published = nil
                receive(.failed(.storage))
            case .failed(let problem): receive(.failed(problem))
            case _ where !ready || plan == nil: return
            case .device(let id, let state):
                switch state {
                case .opened:
                    opened.insert(id)
                    unavailable.remove(id)
                case .detached, .unavailable:
                    opened.remove(id)
                    unavailable = state == .unavailable ? unavailable.union([id]) : unavailable.subtracting([id])
                    cancel(id)
                }
            case .virtualDevice(let id, let services, let keys):
                receive(.senders(services))
                (virtualDeviceID, supported) = (id, keys)
                send(.activate(id))
            case .route(let event) where secure(): send(.resolve(.init(event), edge: event.edge, route: .pass))
            case .sticky(let modifiers): receive(.sticky(modifiers))
            case .variable(let name, let value, _):
                router.assign(value, to: name)
                receive(.variable(name, value))
            case .interrupt(let time): router.interrupt(at: time)
            case .progress(let time): receive(.progress(time))
            case .recorded(let id, let event) where id == capture && !secure():
                capture = nil
                router.capture(event)
            case .recorded: return
            case .route(let event):
                let source = PhysicalEvent.Source(event)
                switch event.edge {
                case .down where event.device != nil && event.instance != nil:
                    forwarded.insert(source)
                    router.route(event)
                case _ where forwarded.contains(source): router.route(event)
                default: return
                }
            case .performed(let decision, let sent):
                let mapped = decision.compactMap { item -> Action? in
                    switch item.edge {
                    case .cancel, .up: return held.removeValue(forKey: item.press)?.output.action
                    case .down:
                        held[item.press] = outputs[item.output.id].map { (decision.start.device, $0) }
                        return held[item.press]?.output.action
                    case .change, .pulse: return outputs[item.output.id]?.action
                    }
                }
                let deferred = Set(decision.emissions.lazy.filter { $0.output.action == .deferred }.map(\.output.id))
                let (delivered, actions) = mapped.emissions.partitioned { deferred.contains($0.output.id) }
                let command = InputRouter<Action>.Decision(
                    bindingID: mapped.bindingID, event: mapped.event, target: mapped.target, route: mapped.route, emissions: actions, start: mapped.start, mandatory: mapped.mandatory,
                    isTerminal: mapped.isTerminal, interruptsPress: false)
                receive(.performed(command, delivered: delivered, sent: sent))
            }
        }
    }
}
