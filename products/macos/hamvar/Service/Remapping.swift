internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarKeyboardProtocol
internal import InputMapping
internal import Keyboard
internal import Logging

// --- [TYPES] ---------------------------------------------------------------------------

actor Remapping {
    struct Source: Sendable {
        let attachment: HIDDiscovery.Attachment
        let input: KeyboardInput
        let vendor: UInt32
        let usages: Set<HIDUsage>

        init(_ connection: HIDConnection, selected: KeyboardInput?) throws(DeviceError) {
            let descriptor = connection.descriptor
            try DeviceError.require(descriptor.transport != .virtual && descriptor.isVirtual != true, .excluded)
            vendor = try DeviceError.require(descriptor.vendorID, or: .unsupportedReport)
            attachment = connection.attachment
            input = selected ?? KeyboardInput(id: UUID(), profile: nil, references: [], builtIn: descriptor.isBuiltIn == true, options: .init())
            let decoder = try KeyboardReport.Decoder(descriptor, elements: connection.elements, swappingISO: input.options.swapsISO)
            try DeviceError.require(decoder.isReplaceable, .unsupportedReport)
            usages = decoder.usages
        }

        var disablesBuiltIn: Bool { !input.builtIn && input.options.disablesBuiltIn }
        var suppressible: Bool { input.builtIn || input.options.treatsAsBuiltIn && !disablesBuiltIn }
    }

    enum Event: Sendable {
        case discovery(HIDDiscovery.Change)
        case inspect(HIDDiscovery.Attachment, Int)
        case opened(UUID, UInt64)
        case input(UUID, UInt64, [KeyboardReport])
        case ended(UUID, UInt64, KeyboardReply.DeviceState)
        case cancellation(Duration)
        case request(KeyboardRequest)
        case timeout(UInt64)
        case due(Duration)
    }

    private struct Reader {
        let epoch: UUID
        let task: Task<Void, Never>
        var opened = false
    }

    let events = AsyncChannel<Event>()
    let lights = Broadcast<Bool>()
    let logger = Logger(label: String(reflecting: Remapping.self))
    private let channel: KeyboardChannel<KeyboardReply>?
    private var attachments: [UInt64: HIDDiscovery.Attachment] = [:]
    private var selected: [UInt64: KeyboardInput]
    private var sources: [UInt64: Source] = [:]
    private var readers: [UInt64: Reader] = [:]
    private var pointing: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private var timer: (due: Duration, task: Task<Void, Never>)?
    private var output: VirtualKeyboard?
    private var services: Set<UInt64> = []
    private var state: KeyState
    private var misses = 0

    init(plan: KeyboardPlan, channel: KeyboardChannel<KeyboardReply>?, context: InputContext, recording: UUID?) {
        self.channel = channel
        selected = plan.selected
        state = KeyState(plan, context: context, recording: recording)
    }

    private var plan: KeyboardPlan { state.plan }
    private var now: Duration { SuspendingClock().systemEpoch.duration(to: .now) }
    private var suppressesBuiltIn: Bool { sources.contains { id, source in source.disablesBuiltIn && readers[id]?.opened == true } }

    // --- [LIFETIME]

    func run(_ requests: AsyncStream<KeyboardRequest>) async {
        let discovery = await UserKeyMappings.discovery()
        defer {
            discovery.cancel()
            lights.finish()
        }
        await withDiscardingTaskGroup { group in
            group.addTask { [events] in
                defer { events.finish() }
                do { try await discovery.forEach { await events.send(.discovery($0)) } } catch where Task.isCancelled { return } catch { await self.reply(.failed(.discovery)) }
            }
            group.addTask { [events] in await requests.prefix { _ in !Task.isCancelled }.forEach { await events.send(.request($0)) } }
            await observePointing()
            await events.forEach { event in
                do throws(DeviceError) {
                    try DeviceError.checkCancellation()
                    try await receive(event, in: discovery)
                    schedule()
                } catch {
                    await stop()
                    switch error {
                    case .cancelled where Task.isCancelled: break
                    default: reply(.failed(.delivery))
                    }
                }
            }
            events.finish()
            group.cancelAll()
            pointing?.cancel()
            await pointing?.value
            await stop()
        }
    }

    private func observePointing() async {
        let rows = plan.snapshot.rules.lazy.flatMap(\.rows)
        let needed = rows.contains { row in row.outputs.contains { $0.lazy || $0.phase != .pressed } }
        switch pointing {
        case nil where needed: pointing = Task { [plan, events] in await Self.observeMice(plan: plan, into: events) }
        case let task? where !needed:
            task.cancel()
            await task.value
            pointing = nil
        default: break
        }
    }

    private func receive(_ event: Event, in discovery: HIDDiscovery) async throws(DeviceError) {
        switch event {
        case .discovery(.matched(let attachment)) where attachment.registryID == output?.deviceID: try inspect(attachment, in: discovery, attempt: 0)
        case .discovery(.matched(let attachment)):
            attachments[attachment.registryID] = attachment
            try await attach(attachment, in: discovery)
        case .discovery(.removed(let attachment)) where attachment.registryID == output?.deviceID: throw .closed
        case .discovery(.removed(let attachment)):
            attachments[attachment.registryID] = nil
            try await detach(attachment.registryID)
        case .inspect(let attachment, let attempt) where output?.deviceID == attachment.registryID && waiting != nil: try inspect(attachment, in: discovery, attempt: attempt)
        case .request(.activate(let id)) where output?.deviceID == id && !services.isEmpty:
            waiting.take()?.cancel()
            openReaders(in: discovery)
        case .request(let request):
            try await apply(state.receive(request, at: now))
            switch request {
            case .configure: try await configure(in: discovery)
            default: break
            }
        case .cancellation(let time): try await apply(state.interrupt(at: time, through: now))
        case .opened(let epoch, let id) where readers[id]?.epoch == epoch:
            let suppressed = suppressesBuiltIn
            readers[id]?.opened = true
            switch sources[id] {
            case let source?:
                reply(.device(source.input.id, .opened))
                let affected = !suppressed && source.disablesBuiltIn ? Set(sources.values.lazy.filter(\.suppressible).map(\.input.id)) : []
                try await affected.async.forEach { device async throws(DeviceError) in try await apply(state.cancel(device: device, at: now)) }
            case nil: break
            }
        case .input(let epoch, let id, let reports) where readers[id]?.epoch == epoch:
            switch sources[id] {
            case let source? where !source.suppressible || !suppressesBuiltIn: try await process(reports, from: source)
            default: break
            }
        case .ended(let epoch, let id, let reason) where readers[id]?.epoch == epoch: try await detach(id, reason: reason)
        case .timeout(let id) where output?.deviceID == id && waiting != nil: throw .deadline
        case .due(let due) where timer?.due == due:
            timer = nil
            try await apply(state.advance(to: now))
        default: break
        }
    }

    private func stop() async {
        timer.take()?.task.cancel()
        probe.take()?.cancel()
        waiting.take()?.cancel()
        let tasks = exchange(&readers, with: [:]).values.map(\.task)
        tasks.forEach { $0.cancel() }
        await withTaskCancellationShield {
            await tasks.async.forEach { await $0.value }
            let final = state.finish(at: now)
            do throws(DeviceError) { try await apply(final) } catch { logger.error("Keyboard release failed") }
            switch output.take() {
            case let keyboard?:
                do throws(DeviceError) { try await keyboard.finish() } catch { logger.error("Keyboard neutralization failed") }
                reply(.retired)
            case nil: break
            }
        }
        services.removeAll()
        switch exchange(&misses, with: 0) {
        case 0: break
        case let count: logger.debug("Late tap cancellations", metadata: ["count": .stringConvertible(count)])
        }
        state = KeyState(plan, context: state.context, recording: state.recording)
    }

    // --- [DISCOVERY]

    private func configure(in discovery: HIDDiscovery) async throws(DeviceError) {
        selected = plan.selected
        let retired = sources.keys.filter { id in
            let next = selected[id]
            let prior = sources[id]?.input
            return next?.id != prior?.id || next?.options != prior?.options || next?.builtIn != prior?.builtIn
        }
        try await retired.async.forEach { id async throws(DeviceError) in try await detach(id) }
        await observePointing()
        let additions = attachments.values.filter { selected[$0.registryID] != nil && sources[$0.registryID] == nil }
        try await additions.async.forEach { attachment async throws(DeviceError) in try await attach(attachment, in: discovery) }
        switch output {
        case let keyboard? where keyboard.standardType != plan.layout || !keyboard.usages.isSuperset(of: plan.outputKeys.compactMap(\.usage)): try await prepare()
        case nil where !sources.isEmpty: try await prepare()
        default: break
        }
    }

    private func attach(_ attachment: HIDDiscovery.Attachment, in discovery: HIDDiscovery) async throws(DeviceError) {
        let id = attachment.registryID
        let input = selected[id]
        switch input {
        case nil where channel != nil: return
        default: break
        }
        let until = ContinuousClock.now.advanced(by: plan.acquisitionTimeout)
        let result = await Result { () async throws(DeviceError) in
            try await discovery.withConnection(to: attachment, until: until) { connection async throws(DeviceError) in try Source(connection, selected: input) }
        }
        switch result {
        case .success(let source):
            sources[id] = source
            switch output {
            case let keyboard? where keyboard.usages.isSuperset(of: source.usages): openReaders(in: discovery)
            default: try await prepare()
            }
        case .failure(let error):
            await Self.drain(error, logger: logger)
            switch input {
            case let input? where !sources.values.contains(where: { $0.input.id == input.id }): reply(.device(input.id, .unavailable))
            default: break
            }
        }
    }

    private func detach(_ id: UInt64, reason: KeyboardReply.DeviceState = .detached) async throws(DeviceError) {
        switch sources.removeValue(forKey: id) {
        case nil: break
        case let source?:
            let reader = readers.removeValue(forKey: id)
            reader?.task.cancel()
            await reader?.task.value
            let device = source.input.id
            switch sources.values.first(where: { $0.input.id == device }) {
            case .some: try await apply(state.detach(reference: id, at: now))
            case nil:
                try await apply(state.cancel(device: device, at: now))
                reply(.device(device, reason))
            }
            switch sources.first {
            case nil: await stop()
            case .some: break
            }
        }
    }

    // --- [VIRTUAL KEYBOARD]

    private func prepare() async throws(DeviceError) {
        switch output {
        case .some: await stop()
        case nil: break
        }
        try DeviceError.checkCancellation()
        let vendor = try DeviceError.require(sources.values.lazy.map(\.vendor).min(), or: .closed)
        let physical = Set(sources.values.lazy.flatMap(\.usages))
        let modifiers = Modifier.allCases.flatMap { [$0.usage, $0.rightUsage].compactMap(\.self) }
        let outputs: [HIDUsage] = plan.outputKeys.compactMap(\.usage)
        let usages = physical.union(outputs).union(modifiers)
        let created = try await VirtualKeyboard(vendorID: vendor, standardType: plan.layout, usages: usages)
        let keyboard = try DeviceError.require(created, or: .openFailed)
        output = keyboard
        waiting = Task { [events, plan, id = keyboard.deviceID] in
            do {
                try await Task.sleep(for: plan.serviceDelays.reduce(plan.acquisitionTimeout, +), clock: .continuous)
                await events.send(.timeout(id))
            } catch { return }
        }
    }

    private func inspect(_ attachment: HIDDiscovery.Attachment, in discovery: HIDDiscovery, attempt: Int) throws(DeviceError) {
        let keyboard = try DeviceError.require(output, or: .closed)
        let senders = try discovery.serviceIDs(for: attachment)
        let keyboards = try DeviceError.catching { try UserKeyMappings.keyboards }
        switch senders.intersection(keyboards.lazy.map(\.id)).first {
        case .some:
            services = senders
            reply(.virtualDevice(keyboard.deviceID, services: services, keys: Set(keyboard.usages.map(InputTrigger.init))))
            switch channel {
            case nil:
                waiting.take()?.cancel()
                openReaders(in: discovery)
            case .some: break
            }
        case nil:
            let delays = plan.serviceDelays
            let delay = delays.indices.contains(attempt) ? delays[attempt] : delays.last ?? plan.acquisitionTimeout
            probe = Task { [events] in
                do {
                    try await Task.sleep(for: delay, clock: .continuous)
                    await events.send(.inspect(attachment, attempt + 1))
                } catch { return }
            }
        }
    }

    private func openReaders(in discovery: HIDDiscovery) {
        switch output {
        case let keyboard? where waiting == nil && !services.isEmpty:
            let pending = sources.filter { readers[$0.key] == nil }
            readers.merge(
                pending.mapValues { source in
                    let epoch = UUID()
                    return Reader(epoch: epoch, task: read(source, in: discovery, replacing: keyboard, epoch: epoch, plan: plan))
                }, uniquingKeysWith: { current, _ in current })
        default: break
        }
    }

    // --- [REPORTS]

    private func process(_ reports: [KeyboardReport], from source: Source) async throws(DeviceError) {
        try await reports.async.forEach { report async throws(DeviceError) in
            let time = try DeviceError.require(report.timestamp.uptime(), or: .inputLost)
            let effects = report.samples.flatMap { _, sample -> [KeyState.Effect] in
                switch sample {
                case .changes(let changes): changes.flatMap { state.input($0.press, change: $0.change, from: source.input.id, on: source.attachment.registryID, at: time) }
                case .unknown: []
                }
            }
            try await apply(effects, at: SuspendingClock().systemEpoch.advanced(by: time))
        }
    }

    private func apply(_ effects: [KeyState.Effect], at instant: SuspendingClock.Instant = .now) async throws(DeviceError) {
        var keys: [KeyboardReport.Change] = []
        var firstDelivery: Duration?
        try await effects.async.forEach { effect async throws(DeviceError) in
            switch effect {
            case .keys(let changes): keys.append(contentsOf: changes)
            case .light(let enabled):
                firstDelivery = firstDelivery ?? now
                try await send(exchange(&keys, with: []), at: instant)
                lights.yield(enabled)
            case .reply(let response):
                switch response {
                case .variable: firstDelivery = firstDelivery ?? now
                default: firstDelivery = nil
                }
                try await send(exchange(&keys, with: []), at: instant)
                reply(response)
            case .performed(let decision):
                let sent = firstDelivery.take() ?? now
                try await send(exchange(&keys, with: []), at: instant)
                reply(.performed(decision, sent: sent))
            case .late: misses += 1
            }
        }
        try await send(keys, at: instant)
    }

    private func send(_ changes: [KeyboardReport.Change], at time: SuspendingClock.Instant) async throws(DeviceError) {
        switch changes.first {
        case nil: break
        case .some:
            let keyboard = try DeviceError.require(output, or: .closed)
            let results = try await keyboard.send(changes, at: time)
            try results.last?.result.get()
            try DeviceError.require(results.count == changes.count, .inputLost)
        }
    }

    private func schedule() {
        let due = state.deadline
        switch timer {
        case let existing? where existing.due == due: break
        default:
            timer?.task.cancel()
            timer = due.map { deadline in
                let task = Task { [events] in
                    do {
                        let clock = SuspendingClock()
                        try await clock.sleep(until: clock.systemEpoch.advanced(by: deadline))
                        await events.send(.due(deadline))
                    } catch { return }
                }
                return (deadline, task)
            }
        }
    }

    private func reply(_ reply: KeyboardReply) {
        do throws(KeyboardChannel<KeyboardReply>.Failure) { try channel?.send(reply) } catch {
            logger.error("Keyboard link closed")
            events.finish()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardPlan {
    fileprivate var selected: [UInt64: KeyboardInput] {
        let owners = keyboards.flatMap { input in input.references.map { ($0, input) } }
        return Dictionary(grouping: owners, by: \.0).compactMapValues { rows in rows.count == 1 ? rows.first?.1 : nil }.filter { $0.value.options.enabled }
    }
}
