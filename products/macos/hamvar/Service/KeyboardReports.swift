internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarKeyboardProtocol
internal import Keyboard
internal import Logging

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Remapping {
    nonisolated func read(_ source: Source, in discovery: HIDDiscovery, replacing output: VirtualKeyboard, epoch: UUID, plan: KeyboardPlan) -> Task<Void, Never> {
        Task { [events, lights, logger] in
            let options = source.input.options
            let reference = source.attachment.registryID
            let access = HIDConnection.Access<KeyboardReport.Decoder>.seized { descriptor, elements throws(DeviceError) in
                let decoder = try KeyboardReport.Decoder(descriptor, elements: elements, replacing: output.usages, swappingISO: options.swapsISO)
                return (decoder.selection(capacity: plan.capacity), decoder)
            }
            do throws(DeviceError) {
                let deadline = ContinuousClock.now.advanced(by: plan.acquisitionTimeout)
                try await discovery.withConnection(to: source.attachment, access: access, until: deadline) { connection, prepared async throws(DeviceError) in
                    let input = try connection.events()
                    await events.send(.opened(epoch, reference))
                    let result = await withDiscardingTaskGroup(returning: Result<Void, DeviceError>.self) { group in
                        defer { group.cancelAll() }
                        switch prepared.capsLockLEDs.first {
                        case .some where options.managesLight:
                            group.addTask {
                                let manual = lights.stream(bufferingPolicy: .bufferingNewest(1))
                                let changes = merge(await output.capsLockChanges(), manual)
                                await changes.prefix { _ in !Task.isCancelled }.forEach { enabled in
                                    do throws(DeviceError) {
                                        let writes = try prepared.capsLockLEDs.map { led throws(DeviceError) in try prepared.capsLock(enabled, on: led.id) }
                                        let results = await connection.update(writes, until: .now.advanced(by: plan.acquisitionTimeout))
                                        let written =
                                            results.count == writes.count
                                            && results.allSatisfy { result in
                                                switch result {
                                                case .written: true
                                                default: false
                                                }
                                            }
                                        try DeviceError.require(written, .unanswered)
                                    } catch { logger.warning("Caps Lock light unavailable") }
                                }
                            }
                        default: break
                        }
                        var decoder = prepared
                        return await Result { () async throws(DeviceError) in
                            try await input.forEach { event async throws(DeviceError) in
                                try DeviceError.checkCancellation()
                                let reports = try decoder.receive(event)
                                switch reports.first {
                                case .some: await events.send(.input(epoch, reference, reports))
                                case nil: break
                                }
                            }
                        }
                    }
                    try result.get()
                }
                try DeviceError.checkCancellation()
                await events.send(.ended(epoch, reference, .detached))
            } catch {
                await Self.drain(error, logger: logger)
                switch error {
                case _ where Task.isCancelled: break
                case .closed, .excluded: await events.send(.ended(epoch, reference, .detached))
                default: await events.send(.ended(epoch, reference, .unavailable))
                }
            }
        }
    }

    nonisolated static func drain(_ error: DeviceError, logger: Logger) async {
        switch error {
        case .closePending(let finish): do throws(DeviceError) { try await withTaskCancellationShield(operation: finish) } catch { logger.error("Keyboard connection could not close") }
        case .aggregate(let errors): await errors.async.forEach { await drain($0, logger: logger) }
        case .transaction(_, let cause), .cleanup(_, let cause): await drain(cause, logger: logger)
        default: break
        }
    }

    // --- [POINTING_DEVICES]

    nonisolated static func observeMice(plan: KeyboardPlan, into events: AsyncChannel<Event>) async {
        let discovery = await HIDDiscovery(matching: [.init(primaryUsage: .genericDesktop(.mouse))])
        defer { discovery.cancel() }
        let selection = HIDConnection.Access<Void>.observing { descriptor, elements throws(DeviceError) in
            try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual, .excluded)
            let controls = elements.lazy.filter { element in
                let usage = element.usage
                return element.type == .input && (usage.page == HIDUsage.ButtonUsage.page || usage == .genericDesktop(.wheel) || usage == .consumer(.acPan))
            }
            try DeviceError.require(!controls.isEmpty, .unsupportedReport)
            return (.init(capacity: plan.capacity, elements: controls.map(\.id)), ())
        }
        let logger = Logger(label: String(reflecting: Self.self))
        await withDiscardingTaskGroup { group in
            defer { group.cancelAll() }
            do {
                try await discovery.forEach { change in
                    switch change {
                    case .removed: break
                    case .matched(let attachment):
                        group.addTask {
                            do throws(DeviceError) {
                                let until = ContinuousClock.now.advanced(by: plan.acquisitionTimeout)
                                try await discovery.withConnection(to: attachment, access: selection, until: until) { connection, _ async throws(DeviceError) in
                                    try await connection.events().forEach { event async throws(DeviceError) in
                                        switch event.input {
                                        case .elements(let values):
                                            let times = values.lazy.filter { ($0.logicalValue ?? $0.integerValue ?? 0) != 0 }.compactMap { $0.timestamp.uptime() }
                                            await times.async.forEach { await events.send(.cancellation($0)) }
                                        default: break
                                        }
                                    }
                                }
                            } catch {
                                await drain(error, logger: logger)
                                switch error {
                                case .cancelled, .closed, .excluded, .unsupportedReport: break
                                default: logger.warning("Mouse unavailable for tap cancellation")
                                }
                            }
                        }
                    }
                }
            } catch { logger.error("Mouse discovery ended") }
        }
    }
}
