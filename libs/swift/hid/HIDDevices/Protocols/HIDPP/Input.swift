private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import MemberwiseInit
private import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    @MemberwiseInit(.fileprivate) public struct Input: Sendable {
        public enum Action: Equatable, Sendable {
            case pressed(Control.ID)
            case released(Control.ID)
            case cancelled(Control.ID)
            case moved(SIMD2<Int16>)
            case refused(Control.ID?, DeviceError)
        }

        public let action: Action
        @Init(default: SuspendingClock().systemEpoch.duration(to: .now)) public let timestamp: Duration
    }

    struct HeldControls: Sendable {
        let diverted: Set<Control.ID>
        let tracked: Set<Control.ID>
        let installedThrough: UInt64
        private(set) var held: [Control.ID] = []
        private(set) var ignored: Set<Control.ID> = []

        mutating func receive(_ event: HIDConnection.Event) throws(DeviceError) -> [Input] {
            try actions(for: event).map { action throws(DeviceError) in Input(action: action, timestamp: try DeviceError.require(event.uptime, or: .inputLost)) }
        }

        mutating func cancel() -> [Input] { exchange(&held, with: []).reversed().map { control in Input(action: .cancelled(control)) } }

        private mutating func actions(for event: HIDConnection.Event) -> [Input.Action] {
            let isInstalled = event.ordinal > installedThrough
            switch event.notification?.kind {
            case .pressed(let controls):
                ignored = isInstalled ? ignored.intersection(controls) : diverted.intersection(controls)
                let current = isInstalled ? controls.filter { control in diverted.contains(control) && !ignored.contains(control) } : []
                let (released, kept) = held.partitioned(by: current.contains)
                let pressed = current.uniqued().filter { control in !kept.contains(control) }
                held = kept + pressed
                return released.map(Input.Action.released) + pressed.map(Input.Action.pressed)
            case .xy(let x, let y): return isInstalled && !tracked.isDisjoint(with: held) ? [.moved(SIMD2(x, y))] : []
            case .link, .wireless, .battery, .hapticStatus, .hostRequest, .wheel, .wheelSwitch, .thumbwheel, .analytics, .rawWheel, nil: return []
            }
        }
    }

    fileprivate final class Source: Sendable {
        let inputs = AsyncChannel<Input>()
        let producer: Task<DeviceError?, Never>

        init(_ produce: @escaping @Sendable (AsyncChannel<Input>) async throws(DeviceError) -> Void) {
            producer = Task { [inputs] in
                defer { inputs.finish() }
                return await DeviceError.failure { () async throws(DeviceError) in try await produce(inputs) }
            }
        }

        deinit {
            producer.cancel()
            inputs.finish()
        }
    }

    fileprivate struct SourceIterator: AsyncIteratorProtocol, ~Sendable {
        var source: Source?

        mutating func next(isolation _: isolated (any Actor)?) async throws(DeviceError) -> Input? {
            let current = source.take()
            let input = await withTaskCancellationHandler {
                await withTaskCancellationShield { await current?.inputs.first { _ in true } }
            } onCancel: {
                current?.producer.cancel()
            }
            switch input {
            case let input?:
                source = current
                return input
            case nil:
                try await current?.producer.value?.raise()
                return nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func diverted(
        _ controls: Set<HIDPP.Control.ID>? = nil, tracking motion: Set<HIDPP.Control.ID> = [], timeout: Duration = .seconds(2)
    ) -> some AsyncSequence<HIDPP.Input, DeviceError> & Sendable {
        PerIterator(iterator: { HIDPP.SourceIterator(source: HIDPP.Source { inputs async throws(DeviceError) in try await divert(controls, tracking: motion, timeout: timeout, into: inputs) }) })
    }

    private func divert(_ controls: Set<HIDPP.Control.ID>?, tracking motion: Set<HIDPP.Control.ID>, timeout: Duration, into inputs: AsyncChannel<HIDPP.Input>) async throws(DeviceError) {
        let deadline = connection.watch.now().advanced(by: timeout)
        let states = try await reportings(of: controls, until: deadline)
        let refusals = states.compactMap { control, state in state.failure.map { failure in HIDPP.Input(action: .refused(control, failure)) } }
        await refusals.async.forEach { input in await inputs.send(input) }
        let available = states.compactMap(\.state.success)
        let tracked = motion.intersection(available.lazy.filter { $0.control.supports(.rawXY) }.map(\.control.id))
        let changes = available.map { state in HIDPP.Diversion.control(.init(settings: tracked.contains(state.control.id) ? [.diverted: true, .rawXY: true] : [.diverted: true]), expecting: state) }
        try DeviceError.require(!changes.isEmpty, .unsupportedRoute)
        let capacity = try DeviceError.require(connection.state.withLock { state in state.capture.selection?.capacity }, or: .unsupportedRoute)
        let notices = connection.notices.stream(bufferingNewest: capacity)
        try await withReporting(changes, until: deadline, restorationTimeout: timeout) { installedThrough async throws(DeviceError) in
            var held = HIDPP.HeldControls(diverted: Set(available.map(\.control.id)), tracked: tracked, installedThrough: installedThrough)
            let failure = await DeviceError.failure { () async throws(DeviceError) in
                try await notices.forEach { missed, event async throws(DeviceError) in
                    try DeviceError.require(missed == 0, .inputLost)
                    let received = event.notification?.target == target ? try held.receive(event) : []
                    await received.async.forEach { input in await inputs.send(input) }
                }
            }
            let cancelled = held.cancel()
            await withTaskCancellationShield { await cancelled.async.forEach { input in await inputs.send(input) } }
            try failure?.raise()
        }
    }

    private func reportings(
        of controls: Set<HIDPP.Control.ID>?, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> [(control: HIDPP.Control.ID?, state: Result<HIDPP.Reporting, DeviceError>)] {
        let entries = try await self.read(HIDPP.controls, until: deadline)
        let selected = entries.filter { entry in entry.success.map { control in controls?.contains(control.id) ?? (control.supports(.diverted) && !control.id.isNative) } ?? true }
        let missing = controls?.subtracting(entries.compactMap(\.success?.id)).sorted() ?? []
        let states = await Array(
            selected.async.map { entry in
                let state = await Result { () async throws(DeviceError) in
                    let control = try entry.get()
                    try DeviceError.require(control.supports(.diverted), .unsupportedReport)
                    let state = try await self.read(HIDPP.reporting(for: control), until: deadline)
                    try DeviceError.require(state[.diverted] != true && state[.persistent] != true && state.remappedTo?.isNative != true, .busy)
                    return state
                }
                return (control: entry.success?.id, state: state)
            })
        return states + missing.map { id in (control: id, state: .failure(.unsupportedRoute)) }
    }
}
