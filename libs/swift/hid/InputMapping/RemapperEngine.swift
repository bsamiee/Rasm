internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import Keyboard
internal import Logging
internal import Pointer

// --- [ENGINE] --------------------------------------------------------------------------

extension KeyboardRemapper {
    actor Engine {
        struct Source: Sendable {
            let attachment: HIDDiscovery.Attachment
            let device: Device
            let vendor: UInt32
            let usages: Set<HIDUsage>

            init(_ connection: HIDConnection, selected: Device) throws(DeviceError) {
                let descriptor = connection.descriptor
                try DeviceError.require(descriptor.transport != .virtual && descriptor.isVirtual != true, .excluded)
                vendor = try DeviceError.require(descriptor.vendorID, or: .unsupportedReport)
                attachment = connection.attachment
                device = selected
                let decoder = try KeyboardReport.Decoder(descriptor, elements: connection.elements, swappingISO: selected.options.swapsISO)
                try DeviceError.require(decoder.isReplaceable, .unsupportedReport)
                usages = Set(decoder.usages.lazy.map(\.canonical))
            }

            var disablesBuiltIn: Bool { !device.builtIn && device.options.disablesBuiltIn }
            var isSuppressible: Bool { device.builtIn || device.options.treatsAsBuiltIn && !disablesBuiltIn }
        }

        enum Event: Sendable {
            case discovery(HIDDiscovery.Change)
            case settled(UInt64)
            case published(UInt64, Set<UInt64>)
            case capsLock(UInt64, Bool)
            case opened(UUID, UInt64)
            case input(UUID, UInt64, [KeyboardReport])
            case ended(UUID, UInt64, Reply.Attachment)
            case pointing(PointerReader.Input)
            case pointer(UUID, Reply.Attachment)
            case request(Request)
            case failed(Reply.Failure)
            case timeout(UInt64)
            case due(Duration)
        }

        private struct Reader {
            let epoch: UUID
            let task: Task<Void, Never>
            var isOpen = false
        }

        private let events = AsyncChannel<Event>()
        private let lights = Broadcast<Bool>()
        private let reply: @Sendable (Reply) -> Void
        private var attachments: [UInt64: HIDDiscovery.Attachment] = [:]
        private var selected: [UInt64: Device]
        private var settling: [UInt64: Task<Void, Never>] = [:]
        private var sources: [UInt64: Source] = [:]
        private var readers: [UInt64: Reader] = [:]
        private var pointing: (owners: [UInt64: Device], task: Task<Void, Never>)?
        private var waiting: Task<Void, Never>?
        private var publishing: Task<Void, Never>?
        private var virtual: HIDDiscovery.Attachment?
        private var virtualPointer: HIDDiscovery.Attachment?
        private var pointer: VirtualPointer?
        private var timer: (due: Duration, task: Task<Void, Never>)?
        private var output: VirtualKeyboard?
        private var locking: Task<Void, Never>?
        private var isStale = false
        private var services: Set<UInt64> = []
        private var state: State
        private let logger = Logger(label: String(reflecting: KeyboardRemapper.self))

        init(plan: Plan, context: RuleContext, recording: UUID?, reply: @escaping @Sendable (Reply) -> Void) {
            self.reply = reply
            selected = plan.selected(\.keyboards)
            state = State(plan, context: context, recording: recording)
        }

        private var plan: Plan { state.plan }
        private var now: Duration { SuspendingClock().systemEpoch.duration(to: .now) }
        private var suppressesBuiltIn: Bool { sources.contains { id, source in source.disablesBuiltIn && readers[id]?.isOpen == true } }

        // --- [LIFETIME]

        func run<Requests: AsyncSequence<Request, Never> & Sendable>(_ requests: Requests) async {
            do throws(DeviceError) { try await serve(requests) } catch {
                logger.error("Pointer delivery failed", metadata: ["reason": "\(error)"])
                reply(.failed(.delivery))
            }
        }

        private func serve<Requests: AsyncSequence<Request, Never> & Sendable>(_ requests: Requests) async throws(DeviceError) {
            let vendor = try plan.needsPointer ? DeviceError.require(plan.vendorID, or: .openFailed) : nil
            func properties(_ descriptor: Data, _ resolutions: [String: NSNumber]) -> HIDVirtualDevice.Properties {
                .init(descriptor: descriptor, vendorID: vendor ?? 0, transport: .virtual, extraProperties: resolutions)
            }
            switch vendor {
            case nil: await listen(requests)
            case .some:
                let configuration = VirtualPointer.Configuration(buttonCount: max(Int(UInt8.max), plan.largestButton), axisWidth: .long)
                try await VirtualPointer.withDevice(configuration, properties: properties) { device async throws(DeviceError) in await self.listen(requests, pointer: device) }
            }
        }

        private func listen<Requests: AsyncSequence<Request, Never> & Sendable>(_ requests: Requests, pointer: VirtualPointer? = nil) async {
            self.pointer = pointer
            let controls: [HIDUsage] = [.genericDesktop(.systemControl), .consumer(.consumerControl), .consumer(.programmableButtons)]
            let pointing: [HIDUsage] = pointer == nil ? [] : [.genericDesktop(.mouse)]
            let discovery = await UserKeyMappings.discovery(including: controls + pointing)
            defer {
                discovery.cancel()
                lights.finish()
            }
            await withDiscardingTaskGroup { group in
                group.addTask { [events] in
                    defer { events.finish() }
                    do { try await discovery.forEach { await events.send(.discovery($0)) } } catch where Task.isCancelled { return } catch { await events.send(.failed(.discovery)) }
                }
                group.addTask { [events] in await requests.prefix { _ in !Task.isCancelled }.forEach { await events.send(.request($0)) } }
                await events.forEach { event in
                    do throws(DeviceError) {
                        try DeviceError.checkCancellation()
                        try await self.receive(event, in: discovery)
                        try await self.refresh()
                        self.schedule()
                    } catch {
                        self.logger.error("Remapping stopped", metadata: ["reason": "\(error)"])
                        await self.stop()
                        let failures: [Reply] = Task.isCancelled && error.isCancellation ? [] : [.failed(.delivery)]
                        failures.forEach(self.reply)
                    }
                }
                events.finish()
                group.cancelAll()
                await stop()
            }
        }

        private func observePointing() async throws(DeviceError) {
            let owners = plan.observesPointing && waiting == nil && !services.isEmpty ? plan.selected(\.pointers) : nil
            switch pointing?.owners {
            case owners: return
            default:
                let previous = pointing.take()
                previous?.task.cancel()
                let released = Set((previous?.owners ?? [:]).values.map(\.id))
                try await released.async.forEach { id async throws(DeviceError) in
                    try await self.apply(self.state.cancel(device: id, at: self.now))
                    self.reply(.device(id, .detached))
                }
                pointing = owners.map { owners in
                    let task = Task { [events, options = plan.options] in
                        await previous?.task.value
                        await Self.observePointers(of: owners, options: options, into: events)
                    }
                    return (owners, task)
                }
            }
        }

        private func receive(_ event: Event, in discovery: HIDDiscovery) async throws(DeviceError) {
            state.tick(milliseconds: Int64(Date.now.timeIntervalSince1970 * 1000), present: plan.session == .unattended ? Set(sources.values.map(\.device.id)) : nil)
            switch event {
            case .discovery(.matched(let attachment)) where attachment.registryID == pointer?.deviceID:
                virtualPointer = attachment
                switch output {
                case nil where !plan.pointers.isEmpty: try await prepare()
                case nil, .some: observeServices(in: discovery)
                }
            case .discovery(.matched(let attachment)) where attachment.registryID == output?.deviceID:
                virtual = attachment
                observeServices(in: discovery)
            case .discovery(.matched(let attachment)):
                let id = attachment.registryID
                attachments[id] = attachment
                settling[id] = Task { [events, delay = plan.options.acquisitionDelay] in
                    do {
                        try await Task.sleep(for: delay)
                        await events.send(.settled(id))
                    } catch { return }
                }
            case .settled(let id):
                settling[id] = nil
                switch attachments[id] {
                case let attachment?: try await attach(attachment, in: discovery)
                case nil: return
                }
            case .discovery(.removed(let attachment)) where attachment.registryID == output?.deviceID || attachment.registryID == pointer?.deviceID: throw .closed
            case .discovery(.removed(let attachment)):
                attachments[attachment.registryID] = nil
                settling.removeValue(forKey: attachment.registryID)?.cancel()
                try await detach(attachment.registryID)
            case .published(let id, let ids) where id == output?.deviceID && services.isEmpty:
                publishing.take()?.cancel()
                services = ids
                reply(.virtualDevice(id, services: ids, keys: Set(output?.usages.map(Trigger.init) ?? [])))
                switch plan.session {
                case .unattended: try await activate(in: discovery)
                case .attended, .secured: return
                }
            case .capsLock(let id, let isLocked) where id == output?.deviceID: try await apply(state.setCapsLock(isLocked))
            case .request(.activate(let id)) where output?.deviceID == id && !services.isEmpty: try await activate(in: discovery)
            case .request(.configure(let plan, let context, let time, let recording)):
                try await apply(state.receive(.configure(plan, context: context, at: time, recording: recording), at: now))
                try await configure(in: discovery)
            case .request(let request): try await apply(state.receive(request, at: now))
            case .pointing(.event(let event)): try await apply(state.pointing(event), at: SuspendingClock().systemEpoch.advanced(by: event.timestamp))
            case .pointing(.stick(let device, let role, let component, let value, let time)):
                try await apply(state.stick(value, of: device, role: role, component: component, at: time), at: SuspendingClock().systemEpoch.advanced(by: time))
            case .pointer(let id, .opened): reply(.device(id, .opened))
            case .pointer(let id, let status):
                try await apply(state.cancel(device: id, at: now))
                reply(.device(id, status))
                try await retire()
            case .opened(let epoch, let id) where readers[id]?.epoch == epoch:
                let wasSuppressing = suppressesBuiltIn
                readers[id]?.isOpen = true
                switch sources[id] {
                case let source?:
                    reply(.device(source.device.id, .opened))
                    let affected = !wasSuppressing && source.disablesBuiltIn ? Set(sources.values.lazy.filter(\.isSuppressible).map(\.device.id)) : []
                    try await affected.async.forEach { device async throws(DeviceError) in try await self.apply(self.state.cancel(device: device, at: self.now)) }
                case nil: return
                }
            case .input(let epoch, let id, let reports) where readers[id]?.epoch == epoch:
                switch sources[id] {
                case let source? where !source.isSuppressible || !suppressesBuiltIn: try await process(reports, from: source)
                default: return
                }
            case .ended(let epoch, let id, let reason) where readers[id]?.epoch == epoch: try await detach(id, reason: reason)
            case .failed(let failure):
                logger.error("Keyboard service failure", metadata: ["operation": "\(failure.rawValue)"])
                reply(.failed(failure))
            case .timeout(let id) where output?.deviceID == id && waiting != nil: throw .deadline
            case .due(let due) where timer?.due == due:
                timer = nil
                try await apply(state.advance(to: now))
            default: return
            }
        }

        private func stop() async {
            let mouse = pointing.take()
            mouse?.task.cancel()
            await mouse?.task.value
            timer.take()?.task.cancel()
            publishing.take()?.cancel()
            locking.take()?.cancel()
            virtual = nil
            waiting.take()?.cancel()
            let tasks = exchange(&readers, with: [:]).values.map(\.task)
            tasks.forEach { $0.cancel() }
            await withTaskCancellationShield {
                await tasks.async.forEach { await $0.value }
                let released = await Result { () async throws(DeviceError) in try await self.apply(self.state.finish(at: self.now)) }
                self.isStale = false
                let retired = self.output.take()
                let neutralized = await Result { () async throws(DeviceError) in try await retired?.finish() }
                let replies: [Reply] = (retired == nil ? [] : [.retired]) + (released.failure == nil && neutralized.failure == nil ? [] : [.failed(.delivery)])
                replies.forEach(self.reply)
            }
            services.removeAll()
            state = State(plan, context: state.context, recording: state.recording)
        }

        // --- [DISCOVERY]

        private func configure(in discovery: HIDDiscovery) async throws(DeviceError) {
            selected = plan.selected(\.keyboards)
            let retired = sources.keys.filter { id in
                let (next, prior) = (selected[id], sources[id]?.device)
                return next?.id != prior?.id || next?.options != prior?.options || next?.builtIn != prior?.builtIn
            }
            try await retired.async.forEach { id async throws(DeviceError) in try await self.detach(id) }
            try await observePointing()
            let additions = attachments.values.filter { selected[$0.registryID] != nil && sources[$0.registryID] == nil && settling[$0.registryID] == nil }
            try await additions.async.forEach { attachment async throws(DeviceError) in try await self.attach(attachment, in: discovery) }
            let isCurrent = output.map { $0.standardType == plan.options.standardType && $0.usages.isSuperset(of: usages) } ?? sources.isEmpty
            isStale = isStale || !isCurrent
        }

        private func refresh() async throws(DeviceError) {
            switch output {
            case _ where !isStale: return
            case .some where !state.isIdle: return
            case .some, nil: try await prepare()
            }
        }

        private func attach(_ attachment: HIDDiscovery.Attachment, in discovery: HIDDiscovery) async throws(DeviceError) {
            let id = attachment.registryID
            switch (selected[id], plan.session) {
            case (nil, .attended), (nil, .secured): return
            case (let device, _):
                let until = ContinuousClock.now.advanced(by: plan.options.acquisitionTimeout)
                let current = plan
                let opened = await Result { () async throws(DeviceError) in
                    try await discovery.withConnection(to: attachment, until: until) { connection async throws(DeviceError) in try Source(connection, selected: current.keyboard(for: connection)) }
                }
                switch (opened, device) {
                case (.success(let source), _):
                    sources[id] = source
                    isStale = isStale || output?.usages.isSuperset(of: source.usages) != true
                    openReaders(in: discovery)
                case (.failure, let device?) where !sources.values.contains(where: { $0.device.id == device.id }): reply(.device(device.id, .unavailable))
                case (.failure, _): return
                }
            }
        }

        private func detach(_ id: UInt64, reason: Reply.Attachment = .detached) async throws(DeviceError) {
            switch sources.removeValue(forKey: id) {
            case nil: return
            case let source?:
                let reader = readers.removeValue(forKey: id)
                reader?.task.cancel()
                await reader?.task.value
                let device = source.device.id
                switch sources.values.first(where: { $0.device.id == device }) {
                case .some: try await apply(state.detach(reference: id, at: now))
                case nil:
                    try await apply(state.cancel(device: device, at: now))
                    reply(.device(device, reason))
                }
                try await retire()
            }
        }

        private func retire() async throws(DeviceError) {
            switch sources.first {
            case nil where plan.pointers.isEmpty: await stop()
            case nil, .some: return
            }
        }

        // --- [VIRTUAL_KEYBOARD]

        private var usages: Set<HIDUsage> {
            let keys = HIDUsage.KeyboardOrKeypadUsage.keyboardA.rawValue...HIDUsage.KeyboardOrKeypadUsage.keyboardF24.rawValue
            let standard: [HIDUsage] = keys.map { HIDUsage(page: HIDUsage.KeyboardOrKeypadUsage.page, usage: $0) }
            let modifiers: [HIDUsage] = Modifier.allCases.flatMap { modifier in [modifier.usage, modifier.rightUsage].compacted() }
            let reported: [HIDUsage] = sources.values.flatMap { source in Array(source.usages) }
            let all: [HIDUsage] = standard + modifiers + reported + Array(plan.keys)
            return Set(all.map { usage in usage.canonical })
        }

        private func prepare() async throws(DeviceError) {
            await stop()
            try DeviceError.checkCancellation()
            let vendor = try DeviceError.require(plan.options.virtualVendorID ?? sources.values.lazy.map(\.vendor).min() ?? plan.vendorID, or: .closed)
            let options = plan.options
            let created = try await VirtualKeyboard(vendorID: vendor, standardType: options.standardType, countryCode: options.countryCode, usages: usages)
            let keyboard = try DeviceError.require(created, or: .openFailed)
            output = keyboard
            locking = Task { [events, id = keyboard.deviceID] in await keyboard.capsLockChanges().forEach { await events.send(.capsLock(id, $0)) } }
            waiting = Task { [events, id = keyboard.deviceID] in
                do {
                    try await Task.sleep(for: options.acquisitionTimeout, clock: .continuous)
                    await events.send(.timeout(id))
                } catch { return }
            }
        }

        private func observeServices(in discovery: HIDDiscovery) {
            switch virtual {
            case let attachment? where services.isEmpty && (pointer == nil || virtualPointer != nil) && publishing == nil:
                publishing = Task { [events, virtualPointer] in
                    let publications = RegistryEntry.changes(matching: "IOHIDEventService") { _ in
                        Result { () throws(DeviceError) -> Set<UInt64> in
                            let keyboard = try discovery.serviceIDs(for: attachment)
                            let mouse = try virtualPointer.map { source throws(DeviceError) in try discovery.serviceIDs(for: source) } ?? []
                            let keyboards = try DeviceError.catching { try UserKeyMappings.keyboards }
                            let waiting = keyboard.isDisjoint(with: keyboards.lazy.map(\.id)) || virtualPointer != nil && mouse.isEmpty
                            return waiting ? [] : keyboard.union(mouse)
                        }
                    }
                    await publications.forEach { result in
                        switch result {
                        case .success(.success(let ids)) where !ids.isEmpty: await events.send(.published(attachment.registryID, ids))
                        case .success(.success): return
                        case .failure, .success(.failure): await events.send(.failed(.discovery))
                        }
                    }
                }
            default: return
            }
        }

        private func activate(in discovery: HIDDiscovery) async throws(DeviceError) {
            waiting.take()?.cancel()
            try await observePointing()
            openReaders(in: discovery)
        }

        private func openReaders(in discovery: HIDDiscovery) {
            switch output {
            case let keyboard? where waiting == nil && !services.isEmpty:
                let pending = sources.filter { readers[$0.key] == nil && keyboard.usages.isSuperset(of: $0.value.usages) }
                readers.merge(
                    pending.mapValues { source in
                        let epoch = UUID()
                        return Reader(epoch: epoch, task: read(source, in: discovery, replacing: keyboard, epoch: epoch))
                    }, uniquingKeysWith: { current, _ in current })
            default: return
            }
        }

        // --- [REPORTS]

        private func read(_ source: Source, in discovery: HIDDiscovery, replacing output: VirtualKeyboard, epoch: UUID) -> Task<Void, Never> {
            let changes = lights.stream(initial: [state.showsLight], bufferingPolicy: .bufferingNewest(1))
            return Task { [events, options = plan.options] in
                let (settings, reference) = (source.device.options, source.attachment.registryID)
                let access = HIDConnection.Access<KeyboardReport.Decoder>.seized { descriptor, elements throws(DeviceError) in
                    let decoder = try KeyboardReport.Decoder(descriptor, elements: elements, replacing: output.usages, swappingISO: settings.swapsISO)
                    return (decoder.selection(capacity: options.capacity), decoder)
                }
                let outcome = await Result { () async throws(DeviceError) in
                    let deadline = ContinuousClock.now.advanced(by: options.acquisitionTimeout)
                    try await discovery.withConnection(to: source.attachment, access: access, until: deadline) { connection, prepared async throws(DeviceError) in
                        let input = try connection.events()
                        await events.send(.opened(epoch, reference))
                        let result = await withDiscardingTaskGroup(returning: Result<Void, DeviceError>.self) { group in
                            defer { group.cancelAll() }
                            group.addTask {
                                let indicators = settings.managesLight ? prepared.capsLockLEDs : []
                                await Self.follow(changes, on: indicators, of: connection, decoder: prepared, timeout: options.acquisitionTimeout, into: events)
                            }
                            var decoder = prepared
                            return await Result { () async throws(DeviceError) in
                                try await input.forEach { event async throws(DeviceError) in
                                    try DeviceError.checkCancellation()
                                    let reports = try decoder.receive(event)
                                    switch reports.first {
                                    case .some: await events.send(.input(epoch, reference, reports))
                                    case nil: return
                                    }
                                }
                            }
                        }
                        try result.get()
                    }
                    try DeviceError.checkCancellation()
                }
                switch outcome.failure {
                case _ where Task.isCancelled: return
                case nil, .closed?, .excluded?: await events.send(.ended(epoch, reference, .detached))
                case .some: await events.send(.ended(epoch, reference, .unavailable))
                }
            }
        }

        private static func follow(
            _ changes: AsyncStream<Bool>, on indicators: [HIDConnection.Element], of connection: HIDConnection, decoder: KeyboardReport.Decoder, timeout: Duration, into events: AsyncChannel<Event>
        ) async {
            await changes.prefix { _ in !Task.isCancelled && !indicators.isEmpty }.forEach { enabled in
                do throws(DeviceError) {
                    let writes = try indicators.map { led throws(DeviceError) in try decoder.capsLock(enabled, on: led.id) }
                    let results = await connection.update(writes, until: .now.advanced(by: timeout))
                    try DeviceError.require(results.count == writes.count && results.allSatisfy { $0 == .written }, .unanswered)
                } catch { await events.send(.failed(.light)) }
            }
        }

        private static func observePointers(of owners: [UInt64: Device], options: Options, into events: AsyncChannel<Event>) async {
            let usages: [HIDUsage.GenericDesktopUsage] = [.mouse, .pointer, .joystick, .gamepad, .multiAxisController]
            let discovery = await HIDDiscovery(matching: usages.map { .init(primaryUsage: .genericDesktop($0)) })
            let session = HIDDiscovery.SessionOptions(request: options.acquisitionTimeout, fallsBackToMetadata: false)
            @Sendable func access(_ attachment: HIDDiscovery.Attachment) -> HIDConnection.Access<PointerReader>? {
                PointerReader.access(device: owners[attachment.registryID], filtering: options.filtersIdleReports ? options.idleReportSources : [], capacity: options.capacity)
            }
            @Sendable func announce(_ status: Reply.Attachment, of device: UUID?) async {
                switch device {
                case let id?: await events.send(.pointer(id, status))
                case nil: return
                }
            }
            @Sendable func report(_ attachment: HIDDiscovery.Attachment, _: DeviceError) async { await announce(.unavailable, of: owners[attachment.registryID]?.id) }
            do throws(DeviceError) {
                try await discovery.withConnections(access: access, options: session, onFailure: report) { session async throws(DeviceError) in
                    var reader = try DeviceError.require(session.prepared, or: .unsupportedReport)
                    let source = try session.connection.events()
                    await announce(.opened, of: reader.device)
                    let result = await Result { () async throws(DeviceError) in
                        try await source.forEach { event async throws(DeviceError) in
                            switch event.input {
                            case .elements(let packet):
                                let inputs = try reader.read(packet, reference: session.attachment.registryID)
                                await inputs.async.forEach { await events.send(.pointing($0)) }
                            default: return
                            }
                        }
                    }
                    await announce(.detached, of: reader.device)
                    try result.get()
                }
            } catch where Task.isCancelled { return } catch { await events.send(.failed(.discovery)) }
        }

        private func process(_ reports: [KeyboardReport], from source: Source) async throws(DeviceError) {
            try await reports.async.forEach { report async throws(DeviceError) in
                let time = try DeviceError.require(report.timestamp.uptime(), or: .inputLost)
                let effects = report.samples.flatMap { _, sample -> [State.Effect] in
                    switch sample {
                    case .changes(let changes):
                        changes.filter { !source.device.ignores($0.press.usage) }.flatMap { press, change in
                            self.state.input(press, change: change, from: source.device.id, on: source.attachment.registryID, at: time)
                        }
                    case .unknown: []
                    }
                }
                try await self.apply(effects, at: SuspendingClock().systemEpoch.advanced(by: time))
            }
        }

        private func apply(_ effects: [State.Effect], at instant: SuspendingClock.Instant = .now) async throws(DeviceError) {
            var keys: [KeyboardReport.Change] = []
            var firstDelivery: Duration?
            try await effects.async.forEach { effect async throws(DeviceError) in
                switch effect {
                case .keys(let changes): keys.append(contentsOf: changes)
                case .pause(let delay):
                    try await self.send(exchange(&keys, with: []), at: instant)
                    try await DeviceError.catching { try await Task.sleep(for: delay) }
                case .pointer(let report):
                    firstDelivery = firstDelivery ?? self.now
                    try await self.send(exchange(&keys, with: []), at: instant)
                    try await DeviceError.require(self.pointer, or: .closed).send(report, at: instant)
                case .light(let enabled):
                    firstDelivery = firstDelivery ?? self.now
                    try await self.send(exchange(&keys, with: []), at: instant)
                    self.lights.yield(enabled)
                case .reply(let response):
                    switch response {
                    case .variable: firstDelivery = firstDelivery ?? self.now
                    default: firstDelivery = nil
                    }
                    try await self.send(exchange(&keys, with: []), at: instant)
                    self.reply(response)
                case .performed(let decision):
                    let sent = firstDelivery.take() ?? self.now
                    try await self.send(exchange(&keys, with: []), at: instant)
                    self.reply(.performed(decision, sent: sent))
                }
            }
            try await send(keys, at: instant)
        }

        private func send(_ changes: [KeyboardReport.Change], at time: SuspendingClock.Instant) async throws(DeviceError) {
            let supported: [KeyboardReport.Change] = changes.filter { change in output?.usages.contains(change.usage) != false }
            let keyboard: VirtualKeyboard? =
                switch supported.first {
                case .some: try DeviceError.require(output, or: .closed)
                case nil: nil
                }
            let results: [(id: HIDReportID, result: Result<Void, DeviceError>)] = try await keyboard?.send(supported, at: time) ?? []
            try results.last?.result.get()
            try DeviceError.require(results.count == supported.count, .inputLost)
        }

        private func schedule() {
            let due = state.deadline
            switch timer {
            case let existing? where existing.due == due: return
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
    }
}
