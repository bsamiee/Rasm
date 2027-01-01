internal import Concurrency
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Observation
internal import Pointer
internal import Synchronization
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MotionDevice {
    nonisolated struct Diversion: Equatable, Sendable {
        var wheel = false
        var fine = false
        var thumb = false
    }

    private struct Ownership<Value: Equatable> {
        let original: Value
        let installed: Value
        var pending: Value?

        func owns(_ live: Value?) -> Bool { live != nil && (live == installed || live == pending) }

        static func replacing(_ live: Value?, with requested: Value?, prior: Self?, submitted: Bool, observed: Value?) -> Self? {
            let held = prior.flatMap { $0.owns(live) && $0.original != live ? $0 : nil }
            switch (live, requested) {
            case (let live?, let value?) where submitted && live != value:
                let original = held?.original ?? live
                switch observed {
                case nil: return Self(original: original, installed: live, pending: value)
                case value: return value == original ? nil : Self(original: original, installed: value)
                default: return observed == live ? held : nil
                }
            default: return observed == nil || observed == live ? held : nil
            }
        }
    }

    let device: Device
    let senders: Set<UInt64>
    let contacts = MotionInput.Contacts()
    private let timeout: Duration
    var reading: Motion.Reading
    @ObservationIgnored private(set) var surface: MultitouchDevice.Surface?
    @ObservationIgnored private(set) var click: TrackpadSettings.Click?
    @ObservationIgnored private var settings = PointerSettings()
    @ObservationIgnored private(set) var pad: MultitouchDevice?
    @ObservationIgnored private var padUpdates: [TrackpadSettings.Update] = []
    @ObservationIgnored private var previousPad: TrackpadSettings? = .init()
    @ObservationIgnored private var sensitivity: Ownership<UInt16>?
    @ObservationIgnored private var activeThreshold: Ownership<HIDPP.SmartShift.Threshold>?
    @ObservationIgnored private var storedThreshold: Ownership<HIDPP.SmartShift.Threshold>?
    @ObservationIgnored private var installed: [PointerFilter.Subject: PointerFilter.Update] = [:]
    @ObservationIgnored private var previous: [PointerFilter.Subject: FilterChange] = [:]
    @ObservationIgnored private var interrupted: Diversion?
    @ObservationIgnored private var reporting: (claim: Diversion, boundary: Deferred<UInt64, DeviceError>, end: Deferred<Void, Never>, task: Task<DeviceError?, Never>)?

    init(_ device: Device, senders: Set<UInt64>, timeout: Duration) {
        self.device = device
        self.senders = senders
        self.timeout = timeout
        reading = .init(id: device.id, isTrackpad: device.kind == .trackpad)
    }

    private var deadline: ContinuousClock.Instant { .now.advanced(by: timeout) }

    func record(_ error: any Error) { reading.record(error) }

    // --- [DISCOVERY]

    func open(services: [PointerFilter.Service], display: Display?) async {
        let attached = services.filter { $0.id.map(senders.contains) == true }
        PointerFilter.Subject.allCases.forEach { subject in
            let supported = attached.filter { $0.support[subject] == true }
            let ids = (supported.isEmpty ? attached.filter { $0.support[subject] == nil } : supported).compactMap(\.id)
            switch (ids.first, ids.count) {
            case (let id?, 1): do { reading.system[subject] = try PointerFilter(serviceID: id).read(subject) } catch { record(error) }
            case (let id?, let count): record(PointerError.service(id, matches: count))
            case (nil, _): break
            }
        }
        switch device.hidpp {
        case let mouse?:
            reading.sensor = await feature { () async throws(DeviceError) in try await mouse.sensor(at: 0, until: deadline) }
            reading.wheel = await feature { () async throws(DeviceError) in try await mouse.wheel(until: deadline) }
            reading.thumb = await feature { () async throws(DeviceError) in try await mouse.thumbwheel(until: deadline) }
            reading.shift = await feature { () async throws(DeviceError) in try await mouse.smartShift(until: deadline) }
        case nil: break
        }
        do {
            let pads = reading.isTrackpad ? try MultitouchDevice.attached() : []
            let matches = pads.filter { $0.registryID.map(device.registryIDs.contains) == true || $0.senderID.map(senders.contains) == true }
            pad = matches.count == 1 ? matches.first : nil
            surface = try pad?.surfaceDimensions()
        } catch { record(error) }
        let snapshot = pad.flatMap { device -> TrackpadSettings.Snapshot? in
            do throws(TrackpadError) { return try device.readSettings() } catch {
                record(error)
                return nil
            }
        }
        reading.supportsThreeFingerDrag = snapshot?.supportsThreeFingerDrag == true
        let driver = snapshot?.driver
        click = driver?.click
        do { try reading.adopt(driver) } catch { record(error) }
        do { try reading.updateCalibration(for: display, reportRate: nil) } catch { record(error) }
    }

    private func feature<Value>(_ read: () async throws(DeviceError) -> Value) async -> Value? {
        do throws(DeviceError) { return try await read() } catch .missingFeature, .unsupportedRoute { return nil } catch {
            record(error)
            return nil
        }
    }

    // --- [SETTINGS]

    func configure(_ next: PointerSettings, display: Display?) async {
        let prior = exchange(&settings, with: next)
        await configureMouse(dpi: next.dpi != prior.dpi, shift: next.release != prior.release)
        do { try reading.updateCalibration(for: display, reportRate: reading.calibration?.reportRate) } catch { record(error) }
        do { try configurePad(next) } catch { record(error) }
        PointerFilter.Subject.allCases.forEach { subject in do { try change(subject) } catch { record(error) } }
    }

    func maintain() async {
        reading.isHeld = false
        PointerFilter.Subject.allCases.forEach { subject in
            switch installed[subject] {
            case let update?:
                do {
                    let current = try PointerFilter(serviceID: update.serviceID).read(subject)
                    switch update.effective {
                    case .success(let last) where last.registryCurves == current.registryCurves && last.index == current.index && last.destination == current.destination && previous[subject] != nil:
                        break
                    default:
                        previous[subject] = nil
                        try change(subject, replacing: current)
                        reading.isHeld = reading.isHeld || previous[subject] != nil
                    }
                } catch { record(error) }
            case nil: break
            }
        }
        await configureMouse(dpi: settings.dpi != nil || sensitivity != nil, shift: settings.release != nil || activeThreshold != nil || storedThreshold != nil, refreshing: true)
    }

    // --- [TRACKPAD]

    private func observe(_ update: TrackpadSettings.Update) throws(TrackpadError) {
        switch update.effective {
        case .success(let state): click = state.driver.click
        case .failure: click = nil
        }
        switch update.failure {
        case let error?: throw error
        case nil: break
        }
    }

    private func restorePad(on pad: MultitouchDevice) throws(TrackpadError) {
        defer { padUpdates.removeAll { $0.pending.isEmpty } }
        _ = try padUpdates.indices.reversed().mapCollectingErrors { index throws(TrackpadError) in
            let restored = try pad.restore(padUpdates[index])
            padUpdates[index] = restored
            try observe(restored)
        }
    }

    private func configurePad(_ settings: PointerSettings) throws(TrackpadError) {
        let desired = TrackpadSettings(
            click: settings.click, forceClick: settings.forceClick, tapToClick: settings.tapToClick, dragging: settings.dragging, quietClick: settings.quietClick,
            inertia: settings.padScroll == .custom ? nil : settings.inertia, ignoreWithMouse: settings.withMouse.map(!))
        switch previousPad {
        case desired: return
        default: break
        }
        let pad = try TrackpadError.require(pad, or: .unavailable)
        let releases = previousPad == nil ? true : try padUpdates.last?.requiresRestore(before: desired) == true
        previousPad = nil
        switch padUpdates.last {
        case .some where releases: try restorePad(on: pad)
        default: break
        }
        switch desired {
        case TrackpadSettings(): break
        default:
            let update = try pad.apply(desired, replacing: pad.readSettings())
            let prior = padUpdates.last
            padUpdates.append(update)
            switch prior {
            case let prior?:
                let merged = try prior.coalescing(update)
                padUpdates = merged.pending.isEmpty ? [] : [merged]
            case nil: padUpdates.removeAll { $0.pending.isEmpty }
            }
            try observe(update)
        }
        previousPad = desired
    }

    // --- [MOUSE]

    private func configureMouse(dpi: Bool, shift: Bool, refreshing: Bool = false) async {
        switch device.hidpp {
        case let mouse?:
            do { try await apply(settings.dpi, to: mouse, enabled: dpi, refreshing: refreshing) } catch { record(error) }
            do { try await release(at: settings.release, on: mouse, enabled: shift, refreshing: refreshing) } catch { record(error) }
        case nil: break
        }
    }

    private func apply(_ dpi: Int?, to mouse: HIDPP.Device, enabled: Bool, refreshing: Bool) async throws(any Error) {
        switch reading.sensor {
        case let sensor? where enabled:
            let live = try await mouse.sensor(at: sensor.index, layout: sensor.layout, until: deadline)
            reading.sensor = live
            let wanted: UInt16
            switch (dpi, sensitivity) {
            case (let dpi?, _):
                let closest = try PointerCalibration.Resolutions(live.resolutions.map(Int.init)).nearest(to: Double(dpi))
                wanted = try DeviceError.require(UInt16(exactly: closest), or: .unsupportedReport)
            case (nil, let claim?) where claim.owns(live.current): wanted = claim.original
            case (nil, let claim?):
                sensitivity = nil
                try DeviceError.require(live.current == claim.original, .conflict)
                return
            case (nil, nil): return
            }
            switch live.current {
            case wanted: sensitivity = Ownership.replacing(live.current, with: nil, prior: sensitivity, submitted: false, observed: live.current)
            default:
                let edit = try await mouse.setDPI(wanted, expecting: live, until: deadline)
                try accept(
                    edit, at: \.sensor, matching: { $0.current == wanted },
                    ownership: { prior, submitted, observed in sensitivity = Ownership.replacing(prior.current, with: wanted, prior: sensitivity, submitted: submitted, observed: observed?.current) })
                reading.isHeld = reading.isHeld || refreshing && dpi != nil
            }
        default: break
        }
    }

    private func release(at raw: UInt8?, on mouse: HIDPP.Device, enabled: Bool, refreshing: Bool) async throws(DeviceError) {
        switch reading.shift {
        case .some where enabled:
            let live = try await mouse.smartShift(until: deadline)
            reading.shift = live
            let wanted = raw.map { $0 == .max ? HIDPP.SmartShift.Threshold.never : .quarterTurnsPerSecond($0) }
            func replacement(_ current: HIDPP.SmartShift.Threshold?, _ claim: inout Ownership<HIDPP.SmartShift.Threshold>?) -> HIDPP.SmartShift.Threshold? {
                let prior = claim
                claim = Ownership.replacing(current, with: nil, prior: prior, submitted: false, observed: current)
                let request = wanted ?? claim?.original
                return current == nil || request == current ? nil : request
            }
            let conflict =
                wanted == nil
                && (activeThreshold.map { !$0.owns(live.active) && $0.original != live.active } == true || storedThreshold.map { !$0.owns(live.stored) && $0.original != live.stored } == true)
            let active = replacement(live.active, &activeThreshold)
            let stored = live.capabilities == nil ? replacement(live.stored, &storedThreshold) : nil
            switch (active, stored) {
            case (nil, nil): break
            default:
                let edit = try await mouse.setSmartShift(.init(active: active, stored: stored), expecting: live, until: deadline)
                try accept(
                    edit, at: \.shift, matching: { (active == nil || active == $0.active) && (stored == nil || stored == $0.stored) },
                    ownership: { prior, submitted, observed in
                        activeThreshold = Ownership.replacing(prior.active, with: active, prior: activeThreshold, submitted: submitted, observed: observed?.active)
                        storedThreshold = Ownership.replacing(prior.stored, with: stored, prior: storedThreshold, submitted: submitted, observed: observed?.stored)
                    })
                reading.isHeld = reading.isHeld || refreshing && wanted != nil
            }
            try DeviceError.require(!conflict, .conflict)
        default: break
        }
    }

    private func accept<Value: Sendable, Request: Sendable>(
        _ edit: HIDConnection.Edit<Value, Request>, at field: WritableKeyPath<Motion.Reading, Value?>, matching matches: (Value) -> Bool, ownership: (Value, Bool, Value?) -> Void
    ) throws(DeviceError) {
        switch edit {
        case .unchanged(let value):
            reading[keyPath: field] = value
            ownership(value, false, value)
            try DeviceError.require(matches(value), .conflict)
        case .attempted(let prior, _, let writes, let stopped, let readback):
            let submitted = writes.contains { write in
                switch write.submission {
                case .success: true
                case .failure: false
                }
            }
            switch readback {
            case .failure(let error):
                ownership(prior, submitted, nil)
                throw error.adding([stopped])
            case .success(let value):
                ownership(prior, submitted, value)
                reading[keyPath: field] = value
                switch DeviceError([stopped, matches(value) ? nil : .conflict]) {
                case let error?: throw error
                case nil: break
                }
            }
        }
    }

    // --- [DIVERSION]

    func diversion(binding: Bool) -> Diversion {
        let wheel = settings.postsWheel
        let thumb = settings.thumb == .custom || binding && reading.thumb != nil
        let request = Diversion(wheel: wheel, fine: wheel && settings.fineSteps == true, thumb: thumb)
        interrupted = interrupted == request ? interrupted : nil
        return interrupted == nil ? request : Diversion()
    }

    func install(_ plan: ScrollDelivery.Plan, in output: ScrollDelivery) async throws(any Error) {
        let claim = plan.claim
        switch reporting {
        case let current? where current.claim == claim:
            try await output.install(plan, after: current.boundary)
            return
        default: try await stopReporting()
        }
        var requested: [HIDPP.Diversion] = []
        switch (claim.wheel, reading.wheel) {
        case (true, let wheel?):
            try DeviceError.require(!wheel.diverted, .busy)
            requested.append(.wheel(.init(diverted: true, highResolution: claim.fine), expecting: wheel))
        case (true, nil): throw DeviceError.unsupportedReport
        default: break
        }
        switch (claim.thumb, reading.thumb) {
        case (true, let thumb?):
            try DeviceError.require(!thumb.diverted, .busy)
            requested.append(.thumbwheel(.init(diverted: true), expecting: thumb))
        case (true, nil): throw DeviceError.unsupportedReport
        default: break
        }
        switch (requested.isEmpty, device.hidpp) {
        case (true, _): try await output.install(plan, after: nil)
        case (false, nil): throw DeviceError.unsupportedRoute
        case (false, let mouse?):
            let ready = Deferred<UInt64, DeviceError>()
            try await output.install(plan, after: ready)
            let end = Deferred<Void, Never>()
            let task = Task { [timeout, deadline, requested, contacts] () -> DeviceError? in
                do throws(DeviceError) {
                    try await mouse.withReporting(requested, until: deadline, restorationTimeout: timeout) { ordinal in
                        contacts.wheel.store(claim.wheel, ordering: .releasing)
                        contacts.thumb.store(claim.thumb, ordering: .releasing)
                        defer {
                            contacts.wheel.store(false, ordering: .releasing)
                            contacts.thumb.store(false, ordering: .releasing)
                        }
                        ready.resolve(ordinal)
                        _ = await end.wait()
                    }
                    return nil
                } catch {
                    ready.resolve(with: .failure(error))
                    return error
                }
            }
            reporting = (claim, ready, end, task)
            do { _ = try await ready.value() } catch {
                try await stopReporting()
                throw error
            }
        }
    }

    func stopReporting(interruptedAt boundary: Deferred<UInt64, DeviceError>? = nil) async throws(DeviceError) {
        switch boundary {
        case let boundary? where boundary !== reporting?.boundary: return
        case .some: interrupted = reporting?.claim
        case nil: break
        }
        let held = reporting.take()
        held?.end.resolve()
        switch await held?.task.value {
        case let failure?: throw failure
        case nil: break
        }
    }

    // --- [FILTER]

    private func change(_ subject: PointerFilter.Subject, replacing current: PointerFilter.Snapshot? = nil) throws(PointerError) {
        switch try FilterChange(subject, reading: reading, settings: settings) {
        case nil: try restore(subject)
        case let request? where request != previous[subject]:
            let initial = try PointerError.require(reading.system[subject], or: .services)
            let filter = PointerFilter(serviceID: initial.serviceID)
            previous[subject] = nil
            let snapshot: PointerFilter.Snapshot =
                switch current {
                case let current?: current
                case nil: try filter.read(subject)
                }
            let update = try filter.apply(request.change, replacing: snapshot)
            installed[subject] = try installed[subject]?.coalescing(update) ?? update
            observe(update)
            try request.confirm(update)
            previous[subject] = request
        default: break
        }
    }

    private func restore(_ subject: PointerFilter.Subject) throws(PointerError) {
        previous[subject] = nil
        switch installed[subject] {
        case let update?:
            let restored = try PointerFilter(serviceID: update.serviceID).restore(update)
            observe(restored)
            _ = try restored.confirmed
            installed[subject] = nil
        case nil: break
        }
    }

    private func observe(_ update: PointerFilter.Update) {
        reading.effective[update.subject] =
            switch update.effective {
            case .success(let value): value
            case .failure: nil
            }
    }

    func close() async {
        await withTaskCancellationShield {
            contacts.live.store(false, ordering: .releasing)
            contacts.clear()
            do { try await stopReporting() } catch { record(error) }
            PointerFilter.Subject.allCases.reversed().forEach { subject in do { try restore(subject) } catch { record(error) } }
            do { try configurePad(.init()) } catch { record(error) }
            settings = .init()
            await configureMouse(dpi: sensitivity != nil, shift: activeThreshold != nil || storedThreshold != nil)
        }
    }
}
