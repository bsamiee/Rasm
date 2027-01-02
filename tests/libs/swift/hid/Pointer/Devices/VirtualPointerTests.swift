internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices
@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private actor Host: HIDConnection.VirtualDevice {
    nonisolated let deviceID: UInt64 = 1
    nonisolated let packets = Recorded<Data>()
    nonisolated let descriptor = Mutex(Data())
    private let registry = HIDDiscovery.Registry()
    private let failure: HIDDeviceError?

    init(failing failure: HIDDeviceError? = nil) { self.failure = failure }

    nonisolated func exclude() -> @Sendable () -> Void { HIDDiscovery.exclude(deviceID: deviceID, registry: registry).cancel }
    nonisolated var isExcluded: Bool { registry.state.withLock { state in state.exclusions[deviceID] != nil } }
    func activate(delegate _: any HIDVirtualDeviceDelegate) {}

    func dispatchInputReport(data: Data, timestamp _: SuspendingClock.Instant) throws(any Error) {
        packets.append(data)
        try failure?.raise()
    }

    nonisolated func run(_ configuration: VirtualPointer.Configuration = .init(), _ body: (VirtualPointer) async throws(DeviceError) -> Void) async throws(DeviceError) {
        try await VirtualPointer.withDevice(
            configuration,
            creating: { reportDescriptor, _ in
                descriptor.withLock { bytes in bytes = reportDescriptor }
                return self
            }, body)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct VirtualPointerTests {
    @Test(arguments: [(0, 8), (3, 9), (12, 10)]) func itsDescriptorDeclaresWhatItsReportsCarry(buttonCount: Int, length: Int) async throws {
        let host = Host()
        try await host.run(.init(buttonCount: buttonCount)) { pointer async throws(DeviceError) in
            try await pointer.send(.init(values: [.genericDesktop(.x): -2, .genericDesktop(.y): 258, .genericDesktop(.wheel): -1, .consumer(.acPan): 7]))
        }
        let descriptor = HIDConnection.Descriptor(bytes: host.descriptor.withLock(\.self))
        #expect(descriptor.failure == nil)
        #expect(descriptor.wireLength(.input, id: nil) == length)
        let packet = try #require(host.packets.elements.first)
        let report = HIDReport(type: .input, id: nil, payload: packet)
        let values = descriptor.fields.filter(\.isRelative).flatMap { field in (0..<field.count).map { index in field.value(at: index, in: report) } }
        expectNoDifference(values, [-2, 258, -1, 7])
        expectNoDifference(try MotionDecoder(descriptor).usages, MotionDecoder.pointing)
    }

    @Test func longAxesDeliverTheWholeMotionWithAHigherButton() async throws {
        let host = Host()
        try await host.run(.init(buttonCount: 33, axisWidth: .long, axes: [.genericDesktop(.x)])) { pointer async throws(DeviceError) in
            try await pointer.send(.init(buttons: [33], values: [.genericDesktop(.x): 65_537]))
        }
        let descriptor = HIDConnection.Descriptor(bytes: host.descriptor.withLock(\.self))
        expectNoDifference(descriptor.wireLength(.input, id: nil), 9)
        let packet = try #require(host.packets.elements.first)
        expectNoDifference(Array(packet), [0, 0, 0, 0, 1, 1, 0, 1, 0])
    }

    @Test func aCancelledPublicationDoesNotEnterTheBody() async {
        let host = Host()
        let executor = ManualExecutor()
        let task = Task(executorPreference: executor) { try await host.run { _ in Issue.record("A cancelled request published a pointer") } }
        task.cancel()
        executor.release()
        await #expect(throws: DeviceError.cancelled) { try await task.value }
        #expect(!host.isExcluded)
    }

    @Test func onlyTheDeclaredAxesOccupyTheReport() async throws {
        let host = Host()
        try await host.run(.init(buttonCount: 0, axes: [.consumer(.acPan), .genericDesktop(.y)])) { pointer async throws(DeviceError) in
            try await pointer.send(.init(values: [.genericDesktop(.y): -256, .consumer(.acPan): 1]))
        }
        expectNoDifference(host.packets.elements, [Data([0, 0xFF, 1, 0])])
    }

    @Test func aReleaseKeepsTheNumberAndAbsoluteAxesAndClearsRelativeCounts() async throws {
        let host = Host()
        let id = try #require(HIDReportID(rawValue: 9))
        let (z, dial) = (HIDUsage.genericDesktop(.z), HIDUsage.genericDesktop(.dial))
        let configuration = VirtualPointer.Configuration(reportID: id, application: .genericDesktop(.joystick), buttonCount: 17, axes: [dial], absoluteAxes: [z])
        try await host.run(configuration) { pointer async throws(DeviceError) in
            try await pointer.send(.init(buttons: [17], values: [z: -2, dial: 3]))
            try await pointer.send(.init(buttons: [1], values: [dial: 1]))
        }
        let descriptor = HIDConnection.Descriptor(bytes: host.descriptor.withLock(\.self))
        #expect(descriptor.wireLength(.input, id: id) == 8)
        #expect(descriptor.collections.first?.usage == .genericDesktop(.joystick))
        expectNoDifference(host.packets.elements, [Data([9, 0, 0, 1, 254, 255, 3, 0]), Data([9, 1, 0, 0, 254, 255, 1, 0]), Data([9, 0, 0, 0, 254, 255, 0, 0])])
    }

    @Test func leavingReleasesHeldButtonsAndTheExclusion() async throws {
        let host = Host()
        try await host.run(.init(buttonCount: 9)) { pointer async throws(DeviceError) in
            #expect(host.isExcluded)
            try await pointer.send(.init(buttons: [1, 9]))
        }
        expectNoDifference(host.packets.elements, [Data([1, 1]) + Data(count: 8), Data(count: 10)])
        #expect(!host.isExcluded)
    }

    @Test func readingThePointerReturnsHeldButtonsWithoutRepeatingMovement() throws {
        let reports = VirtualPointer.Delegate(.init(buttonCount: 9, axes: [.genericDesktop(.x), .genericDesktop(.y)]))
        expectNoDifference(try reports.get(.input, id: nil, maxSize: 6), Data(count: 6))
        reports.accept(Data([1, 0x80, 1, 2, 3, 4]))
        expectNoDifference(try reports.get(.input, id: nil, maxSize: 6), Data([1, 0x80, 0, 0, 0, 0]))
        #expect(throws: HIDDeviceError.messageTooLarge) { try reports.get(.input, id: nil, maxSize: 5) }
        #expect(throws: HIDDeviceError.unsupported) { try reports.get(.feature, id: nil, maxSize: 6) }
    }

    @Test func aFailedPressIsStillReleased() async {
        let host = Host(failing: .ioError)
        await #expect(throws: DeviceError.self) { try await host.run { pointer async throws(DeviceError) in try await pointer.send(.init(buttons: [2])) } }
        expectNoDifference(host.packets.elements, [Data([2]) + Data(count: 8), Data(count: 9)])
    }

    @Test(arguments: [VirtualPointer.Report(buttons: [0]), .init(buttons: [4]), .init(values: [.genericDesktop(.z): 1])]) func aReportBeyondTheDeclaredInputsIsRefused(
        report: VirtualPointer.Report
    ) async {
        let host = Host()
        await #expect(throws: DeviceError.unsupportedReport) { try await host.run { pointer async throws(DeviceError) in try await pointer.send(report) } }
        expectNoDifference(host.packets.elements, [])
    }

    @Test(arguments: [
        VirtualPointer.Configuration(buttonCount: 0, axes: []), .init(buttonCount: .max), .init(buttonCount: -1), .init(countsPerInch: .nan), .init(scrollCountsPerInch: .infinity),
        .init(countsPerInch: 0), .init(scrollCountsPerInch: -1), .init(scrollAxisCountsPerInch: [1, 1, .nan]), .init(absoluteAxes: [.genericDesktop(.x)])
    ]) func anUnrepresentableDescriptorIsRejectedBeforePublication(configuration: VirtualPointer.Configuration) async {
        let host = Host()
        await #expect(throws: DeviceError.unsupportedReport) { try await host.run(configuration) { _ in } }
        expectNoDifference(host.descriptor.withLock(\.self), Data())
    }

    @Test func aPointerIsClosedOnceItsScopeHasEnded() async throws {
        let (host, escaped) = (Host(), Recorded<VirtualPointer>())
        try await host.run { pointer in escaped.append(pointer) }
        let pointer = try #require(escaped.elements.first)
        await #expect(throws: DeviceError.closed) { try await pointer.send(.init()) }
    }
}
