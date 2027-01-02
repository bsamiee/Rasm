internal import Algorithms
public import CasePaths
internal import CoreGraphics
public import CoreHID
internal import Encoding
public import Foundation
public import HIDDevices
public import Keyboard
internal import MemberwiseInit
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardRemapper: Sendable {
    public struct Rules<Action: Codable & Hashable & Sendable>: Sendable {
        public let local: RuleSnapshot<Output>
        public let forwarded: Set<Trigger>
        let outputs: [UUID: TriggerBinding<Action>.Output]
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var ignoresPointers: Bool = true
        public var excludedVendors: Set<UInt32> = [0x1050]

        public func includes(_ interfaces: Set<HIDConnection.Descriptor.Identity>) -> Bool {
            let traits = RuleContext.Device(interfaces: interfaces).traits
            let isPointer = traits.contains(.pointer) && !ignoresPointers && !interfaces.contains(where: \.isApple)
            let isExcluded = interfaces.contains { $0.vendorID.map(excludedVendors.contains) == true }
            return !isExcluded && (traits.contains(.keyboard) || isPointer)
        }
    }

    @MemberwiseInit(.public) public struct Device: Codable, Hashable, Sendable {
        @DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Options: Hashable, Sendable {
            public var enabled: Bool?
            public var managesLight: Bool = true
            public var swapsISO: Bool = false
            public var ignoresVendorEvents: Bool = false
            public var treatsAsBuiltIn: Bool = false
            public var disablesBuiltIn: Bool = false
            public var motion: MotionTransform = .init()
            public var sticks: StickMotion = .init()
        }

        public let id: UUID
        public let profile: UUID?
        public let references: Set<UInt64>
        public let builtIn: Bool
        public let options: Options
        @Init(default: []) public let interfaces: Set<HIDConnection.Descriptor.Identity>

        public func isEnabled(under policy: Policy) -> Bool { options.enabled ?? policy.includes(interfaces) }

        func ignores(_ usage: HIDUsage) -> Bool { options.ignoresVendorEvents && !interfaces.contains(where: \.isApple) && (usage.page == Modifier.function.usage.page || usage.page >= 0xFF00) }

        func matches(_ descriptor: HIDConnection.Descriptor) -> Bool {
            let (attached, shared) = (descriptor.identity, descriptor.identities)
            return interfaces.contains { identity in
                let isSame: Bool = identity == attached || !identity.identities.isDisjoint(with: shared)
                let isBuiltInTwin: Bool = identity.isBuiltIn == true && attached.isBuiltIn == true && identity.vendorID == attached.vendorID && identity.productID == attached.productID
                return isSame || isBuiltInTwin
            }
        }
    }

    public enum Session: String, Codable, Hashable, Sendable {
        case attended
        case secured
        case unattended
    }

    @DefaultedCodable @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Options: Hashable, Sendable {
        public var standardType: KeyboardReport.StandardType = .ansi
        public var countryCode: UInt8?
        public var virtualVendorID: UInt32?
        public var policy: Policy = .init()
        public var heldKeys: Set<Trigger> = []
        public var runsUnattended: Bool = false
        public var filtersIdleReports: Bool = true
        public var idleReportSources: [DevicePattern] = [DevicePattern(vendorID: 0x057E, productID: 0x2009, transport: HIDDeviceTransport.usb.platformName)]
        public var mouseKeyScale: Double = 1
        public var pointerInterval: Duration = .milliseconds(20)
        public var cancelWindow: Duration = .milliseconds(50)
        public var acquisitionDelay: Duration = .seconds(1)
        public var acquisitionTimeout: Duration = .seconds(2)
        public var sleepDelay: Duration = .milliseconds(500)
        public var capacity: Int = 256
    }

    @MemberwiseInit(.public) public struct Plan: Codable, Hashable, Sendable {
        public var rules: RuleSnapshot<Output>
        public var forwarded: Set<Trigger> = []
        public var keyboards: [Device] = []
        public var pointers: [Device] = []
        public var session: Session = .attended
        public var options: Options = .init()

        public var unattended: Self? {
            func holds(_ binding: TriggerBinding<Output>) -> Bool {
                let isReachable = binding.trigger.leaves.allSatisfy { $0.isKeyboardInput || $0.isPointing && !pointers.isEmpty }
                return binding.enabled && isReachable && binding.condition.holdsUnattended && binding.outputs.allSatisfy { $0.action != .deferred && $0.condition.holdsUnattended }
            }
            let rules = (options.runsUnattended ? self.rules.rules : []).filter { $0.enabled && $0.condition.holdsUnattended }.compactMap { rule -> MappingRule<Output>? in
                let bindings = rule.bindings.filter(holds)
                return bindings.isEmpty ? nil : MappingRule(id: rule.id, condition: rule.condition, bindings: bindings)
            }
            var next = self
            (next.rules, next.forwarded, next.session) = (RuleSnapshot(rules: rules, timing: self.rules.timing), [], .unattended)
            (next.options.heldKeys, next.options.cancelWindow) = ([], .zero)
            return rules.isEmpty ? nil : next
        }

        private var outputs: some Sequence<Output> { rules.bindings.lazy.flatMap(\.outputs).map(\.action) }
        private var devices: [Device] { keyboards + pointers }
        var keys: Set<HIDUsage> { Set(chain(options.heldKeys.lazy.compactMap(\.usage), outputs.flatMap(\.usages))) }
        var overridesLight: Bool { outputs.contains { $0.is(\.light) } }
        var settings: [UUID: Device] { Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }) }
        var identities: [UUID: RuleContext.Device] { settings.mapValues { RuleContext.Device(interfaces: $0.interfaces, isBuiltInKeyboard: $0.builtIn || $0.options.treatsAsBuiltIn) } }
        var vendorID: UInt32? { options.virtualVendorID ?? devices.lazy.flatMap(\.interfaces).compactMap(\.vendorID).min() }
        var needsPointer: Bool { !pointers.isEmpty || outputs.contains(where: \.movesPointer) }
        var largestButton: Int { outputs.compactMap { $0[case: \.pointer] }.flatMap(\.buttons).map(\.usage).max() ?? 0 }
        var observesPointing: Bool { !pointers.isEmpty || rules.bindings.contains { binding in binding.outputs.contains { $0.lazy || $0.phase != .pressed } } }

        func selected(_ devices: KeyPath<Self, [Device]>) -> [UInt64: Device] {
            let owners = self[keyPath: devices].flatMap { device in device.references.map { ($0, device) } }
            return Dictionary(grouping: owners, by: \.0).compactMapValues { claims in claims.count == 1 ? claims.first?.1 : nil }.filter { $0.value.isEnabled(under: options.policy) }
        }

        func keyboard(for connection: HIDConnection) throws(DeviceError) -> Device {
            let matches = keyboards.filter { device in
                session == .unattended && !device.interfaces.isEmpty ? device.matches(connection.descriptor) : device.references.contains(connection.attachment.registryID)
            }
            let device = try DeviceError.require(matches.count == 1 ? matches.first : nil, or: .excluded)
            try DeviceError.require(device.isEnabled(under: options.policy), .excluded)
            return device
        }
    }

    @CasePathable @dynamicMemberLookup public enum Output: Codable, Hashable, Sendable {
        case key(page: UInt16, usage: UInt16)
        case modifiers(Set<Modifier>)
        case input
        case stickyKeys([Trigger], StickyChange)
        case light(Bool?)
        case variable(VariableAssignment)
        case pointer(MouseKey)
        case motion(MotionTransform)
        case scroll(MotionScroll)
        case deferred

        public static func sticky(_ modifiers: Set<Modifier>, on side: Modifier.Side = .any, change: StickyChange = .toggle) -> Self {
            let keys: [Trigger] = Modifier.allCases.filter { modifiers.contains($0) }.map { modifier in
                let usage: HIDUsage = side == .right ? modifier.rightUsage ?? modifier.usage : modifier.usage
                return Trigger(usage)
            }
            return .stickyKeys(keys, change)
        }

        var movesPointer: Bool {
            switch self {
            case .pointer, .motion, .scroll: true
            case .key, .modifiers, .input, .stickyKeys, .light, .variable, .deferred: false
            }
        }

        public var trigger: Trigger? {
            switch projection {
            case .event(let trigger, _): trigger
            case .input, .assignment, .effect: nil
            }
        }

        public var usages: [HIDUsage] {
            switch self {
            case .key(let page, let usage): [HIDUsage(page: page, usage: usage)]
            case .modifiers(let modifiers): Modifier.allCases.filter(modifiers.contains).map(\.usage)
            case .stickyKeys(let keys, _): keys.compactMap(\.usage)
            case .input, .light, .variable, .pointer, .motion, .scroll, .deferred: []
            }
        }

        public var projection: ActionProjection {
            switch self {
            case .key(let page, let usage): .event(.key(page: page, usage: usage))
            case .modifiers: usages.first.map { .event(Trigger($0), flags: CGEventFlags(usages.dropFirst().compactMap(Modifier.flags(for:)))) } ?? .effect
            case .input: .input
            case .variable(let assignment): .assignment(assignment)
            case .pointer(let key): key.button.map { .event(.button($0)) } ?? .effect
            case .stickyKeys, .light, .motion, .scroll, .deferred: .effect
            }
        }
    }

    public enum Request: Codable, Sendable {
        case configure(Plan, context: RuleContext, at: Duration, recording: UUID?)
        case publish(Plan?)
        case activate(UInt64)
        case context(RuleContext, at: Duration)
        case progress(through: Duration, cancellation: Duration?)
        case resolve(PhysicalEvent.Source, edge: PhysicalEvent.Edge, route: PhysicalEvent.Route)
        case perform(InputRouter<Output>.Emission, for: PhysicalEvent)
        case record(UUID?)
        case pause
        case disable
    }

    public enum Reply: Codable, Sendable {
        public enum Attachment: String, Codable, Sendable {
            case opened
            case detached
            case unavailable
        }

        public enum Failure: String, CaseIterable, Codable, Sendable {
            case storage
            case discovery
            case delivery
            case light
            case power

            public var isFatal: Bool {
                switch self {
                case .discovery, .delivery: true
                case .storage, .light, .power: false
                }
            }
        }

        case ready(build: String)
        case revoked
        case paused
        case disabled
        case virtualDevice(UInt64, services: Set<UInt64>, keys: Set<Trigger>)
        case retired
        case device(UUID, Attachment)
        case variable(String, VariableValue?, at: Duration)
        case sticky(Set<Modifier>)
        case progress(through: Duration)
        case interrupt(at: Duration)
        case performed(InputRouter<Output>.Decision, sent: Duration)
        case route(PhysicalEvent)
        case recorded(UUID, PhysicalEvent)
        case failed(Failure)
    }

    private let plan: Plan
    private let context: RuleContext
    private let recording: UUID?

    public init(_ plan: Plan, context: RuleContext = RuleContext(), recording: UUID? = nil) { (self.plan, self.context, self.recording) = (plan, context, recording) }

    public func run<Requests: AsyncSequence<Request, Never> & Sendable>(_ requests: Requests, replying reply: @escaping @Sendable (Reply) -> Void) async {
        await Engine(plan: plan, context: context, recording: recording, reply: reply).run(requests)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RuleSnapshot {
    public func keyboardRules(
        repeating timing: (delay: Duration, interval: Duration), includingPointing: Bool = false, functionKeys: FunctionKeys<Action>? = nil, _ output: (Action) -> KeyboardRemapper.Output
    ) -> KeyboardRemapper.Rules<Action> {
        func served(_ binding: TriggerBinding<Action>) -> TriggerBinding<Action>? {
            let isServed = binding.trigger.isKeyboardInput || includingPointing && binding.trigger.leaves.allSatisfy { $0.isKeyboardInput || $0.isPointing }
            var row = binding
            row.outputs = binding.disposition == .run ? binding.outputs : []
            return binding.enabled && isServed ? row : nil
        }
        var shared = self.timing
        (shared.repeatDelay, shared.repeatInterval) = (shared.repeatDelay ?? timing.delay, shared.repeatInterval ?? timing.interval)
        let source = RuleSnapshot(rules: rules.filter(\.enabled).map { $0.withBindings($0.bindings.compactMap(served)) }.filter { !$0.bindings.isEmpty }, timing: shared)
        let launching = RuleSnapshot(rules: functionKeys.map { [$0.launching] } ?? [], timing: shared)
        let projected = activeBindings().map(\.binding).filter { binding in !includingPointing || !binding.trigger.leaves.contains(where: \.isPointing) }
        let outputs = chain(source.bindings, launching.bindings).flatMap(\.outputs)
        let mapped = source.map { output($0.action) }
        let layered = functionKeys.map { mapped.functionLayer(standard: $0.areStandard) } ?? mapped
        return KeyboardRemapper.Rules(
            local: RuleSnapshot<KeyboardRemapper.Output>(rules: layered.rules + launching.map { output($0.action) }.rules, timing: shared),
            forwarded: Self.forwardedKeys(of: projected) { output($0).trigger }, outputs: Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    private static func forwardedKeys(of bindings: [TriggerBinding<Action>], emitting trigger: (Action) -> Trigger?) -> Set<Trigger> {
        let groups = bindings.compactMap { binding -> (keys: Set<Trigger>, isMixed: Bool)? in
            let outputs = binding.disposition == .run ? binding.outputs : []
            let substitutions = binding.stage == .simpleModifications ? outputs.filter { $0.phase == .pressed }.compactMap { trigger($0.action) } : []
            let members = Set(binding.trigger.leaves).union(substitutions)
            let keys = members.filter(\.isKeyboardInput)
            let isMixed = outputs.contains(where: \.phase.directsMotion) || keys.count != members.count
            return keys.isEmpty || !isMixed && keys.count == 1 ? nil : (keys, isMixed)
        }
        let starts = Set(groups.lazy.filter(\.isMixed).flatMap(\.keys))
        let edges = groups.lazy.flatMap { group in group.keys.lazy.map { ($0, group.keys) } }
        let adjacent = starts.isEmpty ? [:] : Dictionary(edges, uniquingKeysWith: { neighbors, members in neighbors.union(members) })
        let connected = sequence(state: (pending: starts, seen: Set<Trigger>())) { state in
            state.pending.popFirst().map { key in
                state.seen.insert(key)
                state.pending.formUnion(adjacent[key, default: []].subtracting(state.seen))
                return key
            }
        }
        return adjacent[.anyKey] == nil ? Set(connected) : [.anyKey]
    }
}

extension RuleCondition {
    fileprivate var holdsUnattended: Bool {
        leaves.allSatisfy { leaf in
            switch leaf {
            case .changed, .keyboardType, .profile, .device, .deviceMatching, .present, .presentMatching, .variable, .expression: true
            case .all, .any, .not, .application, .applicationMatching, .inputSource, .inputSourceMatching, .window, .windowMatching, .hour, .region, .fingers, .display, .button: false
            }
        }
    }
}
