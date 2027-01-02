internal import CDarwin.DiskArbitration
internal import Concurrency
internal import CustomDump
internal import DiskArbitration
internal import Foundation
internal import IOKit
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Disks

// --- [FIXTURES] ------------------------------------------------------------------------

private let busy = Disk.Refusal(status: MachStatus(DAReturn(truncatingIfNeeded: kDAReturnBusy)), explanation: "held by Finder", process: 7)
private let share = Disk.ID.volume(URL(filePath: "/Volumes/Share", directoryHint: .isDirectory))
private let (own, peer, outsider) = (ProcessInstance(pid: 100, started: 1), ProcessInstance(pid: 101, started: 1), ProcessInstance(pid: 202, started: 1))
private let archive = ProcessInstance(pid: 102, started: 1)

private struct Record: Sendable {
    let node: String?
    var values: [String: any Sendable]?

    init(_ node: String? = nil, named name: String = "Work", at path: String? = nil, media: String = "IOService:/disk4", whole: Bool? = nil) {
        self.node = node
        let folder = path.map { path in URL(filePath: path, directoryHint: .isDirectory) }
        let facts: [String: (any Sendable)?] = [
            kDADiskDescriptionVolumeNameKey as String: name, kDADiskDescriptionVolumePathKey as String: folder, kDADiskDescriptionMediaPathKey as String: media,
            kDADiskDescriptionMediaBSDMajorKey as String: 1, kDADiskDescriptionMediaBSDMinorKey as String: 2, kDADiskDescriptionMediaBSDNameKey as String: node,
            kDADiskDescriptionMediaWholeKey as String: whole
        ]
        values = facts.compactMapValues(\.self)
    }

    func disk() throws -> Disk {
        var fields = Disk.Fields(values: values ?? [:])
        return try #require(Disk(node: node, &fields))
    }
}

private final class FakeSession: Sendable {
    let context = Deferred<UInt, Never>()
    let schedules: AsyncStream<Bool>
    private let schedule: AsyncStream<Bool>.Continuation
    private let find: @Sendable (Disk.ID) -> Record?

    init(finding find: @escaping @Sendable (Disk.ID) -> Record? = { _ in nil }) {
        self.find = find
        (schedules, schedule) = AsyncStream<Bool>.makeStream()
    }

    func arbitration(isAvailable: Bool = true, whole: Record? = nil) -> Disk.Arbitration<FakeSession, Record> {
        unsafe Disk.Arbitration(
            create: { isAvailable ? self : nil }, schedule: { session, queue in session.schedule.yield(queue != nil) },
            observe: { session, context in session.context.resolve(UInt(bitPattern: context)) }, approve: { session, context in session.context.resolve(UInt(bitPattern: context)) },
            lookup: { session, id in session.find(id) }, node: { record in record.node }, description: { record in record.values }, whole: { _ in whole })
    }

    func scheduled(_ count: Int) async -> [Bool] { await schedules.prefix(count).reduce(into: []) { read, isScheduled in read.append(isScheduled) } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DiskTests {

    // --- [DESCRIPTIONS]

    @Test func readsEachFactInTheTypeDiskArbitrationStatesItIn() throws {
        let identifier = "0D3F0B1E-58A6-4E6A-9C2B-1D8D5A0E7C11"
        let uuid: CFUUID = try #require(CFUUIDCreateFromString(nil, identifier as CFString))
        let values: [String: Any] = [
            kDADiskDescriptionVolumeUUIDKey as String: uuid, kDADiskDescriptionVolumeMountableKey as String: true as NSNumber, kDADiskDescriptionMediaSizeKey as String: 5_000_000_000 as NSNumber,
            kDADiskDescriptionMediaUUIDKey as String: "no identifier", kDADiskDescriptionAppearanceTimeKey as String: 123.5 as NSNumber
        ]
        var (fields, unnamed) = (Disk.Fields(values: values), Disk.Fields(values: values))
        let disk = try #require(Disk(node: "disk4s1", &fields))
        expectNoDifference(disk.id, .device("disk4s1"))
        expectNoDifference(disk.volume.uuid, UUID(uuidString: identifier))
        expectNoDifference(disk.volume.isMountable, true)
        expectNoDifference(disk.media.size, 5_000_000_000)
        expectNoDifference(disk.media.uuid, nil)
        expectNoDifference(disk.appearanceDate, Date(timeIntervalSinceReferenceDate: 123.5))
        expectNoDifference(Disk(node: nil, &unnamed), nil)
    }

    @Test func wrongFieldTypesLeaveOnlyTheValidFacts() throws {
        var fields = Disk.Fields(values: [
            kDADiskDescriptionVolumeNameKey as String: "Work", kDADiskDescriptionVolumeMountableKey as String: NSNumber(value: 1), kDADiskDescriptionMediaSizeKey as String: NSNumber(value: true),
            kDADiskDescriptionMediaBlockSizeKey as String: NSNumber(value: 7.0), kDADiskDescriptionAppearanceTimeKey as String: NSNumber(value: Double.nan)
        ])
        let disk = try #require(Disk(node: "disk4s1", &fields))
        #expect(disk.volume.name == "Work")
        #expect(disk.volume.isMountable == nil)
        #expect(disk.media.size == nil)
        #expect(disk.media.blockSize == nil)
        #expect(disk.appearanceDate == nil)
    }

    @Test func aRefusalStatesItsReasonAndTheProcessBehindIt() {
        expectNoDifference(busy.description, "held by Finder (process 7)")
        expectNoDifference(Disk.Refusal(status: busy.status, explanation: nil, reporting: 0).description, busy.status.name)
        expectNoDifference(Disk.Refusal(status: busy.status, explanation: "", reporting: -1).description, "")
    }

    // --- [CONNECTIONS]

    @Test func listsNothingBeforeTheListIsWholeAndForgetsAShareOnceItIsUnmounted() throws {
        let (drive, share, other) = (try Record("disk4s1").disk(), try Record(at: "/Volumes/Share").disk(), try Record(at: "/Volumes/Other").disk())
        let renamed = try Record("disk4s1", named: "Archive").disk()
        let changes: [(Disk.Change, mounted: Set<Disk.ID>?)] = [
            (.appeared(drive), nil), (.appeared(share), nil), (.listed, nil), (.appeared(other), nil), (.appeared(other), nil), (.changed(renamed, fields: []), nil), (.disappeared(nil), nil),
            (.disappeared(nil), [other.id]), (.disappeared(drive.id), nil), (.disappeared(nil), [])
        ]
        var connections = Disk.Connections()
        let lists = changes.map { change, mounted in connections.apply(change, mounted: mounted) }
        expectNoDifference(lists, [nil, nil, [drive, share], [drive, share, other], nil, [renamed, share, other], nil, [renamed, other], [other], []])
    }

    @Test func anObserverHearsWhichFieldsChangedAndOfAListThatFailed() async throws {
        let session = FakeSession()
        let arbitration = session.arbitration()
        let heard = Recorded<[any PartialKeyPath<Disk> & Sendable]?>()
        let lists = try Disk.connected(
            observing: { change in
                switch change {
                case .changed(_, let fields): heard.append(fields)
                case .enumerationFailed: heard.append(nil)
                case .appeared, .disappeared, .listed, .unreadable: ()
                }
            }, through: arbitration, mounted: { nil })
        let context = unsafe UnsafeMutableRawPointer(bitPattern: await session.context.wait().get())
        let (drive, share, renamed) = (Record("disk4s1"), Record(at: "/Volumes/Share"), Record("disk4s1", named: "Archive"))
        [drive, share].forEach { record in unsafe Disk.report(in: context) { _ in arbitration.appeared(record) } }
        unsafe Disk.report(in: context) { _ in .listed }
        unsafe Disk.report(in: context) { _ in .disappeared(nil) }
        unsafe Disk.report(in: context) { isObserved in arbitration.changed(renamed, keys: [kDADiskDescriptionVolumeNameKey as String], isObserved: isObserved) }
        var iterator = lists.makeAsyncIterator()
        let opening = await iterator.next()
        let changed = await iterator.next()
        expectNoDifference([opening, changed], [[try drive.disk(), try share.disk()], [try renamed.disk(), try share.disk()]])
        let fields: [[PartialKeyPath<Disk>]?] = heard.elements.map { fields in fields?.map { field in field as PartialKeyPath<Disk> } }
        #expect(fields == [nil, [\Disk.volume.name]])
    }

    @Test func aListNobodyReadsClosesItsSession() async throws {
        let session = FakeSession()
        do {
            let lists = try Disk.connected(observing: nil, through: session.arbitration(), mounted: { [] })
            extendLifetime(lists)
        }
        let schedules = await session.scheduled(2)
        expectNoDifference(schedules, [true, false])
    }

    @Test(arguments: [[], [Disk.Change.listed]]) func aCancelledPullClosesTheSessionOfAListStillHeld(changes: [Disk.Change]) async throws {
        let session = FakeSession()
        let lists = try Disk.connected(observing: nil, through: session.arbitration(), mounted: { [] })
        let context = unsafe UnsafeMutableRawPointer(bitPattern: await session.context.wait().get())
        changes.forEach { change in unsafe Disk.report(in: context) { _ in change } }
        let opening = changes.isEmpty ? nil : await lists.first { _ in true }
        let reader = Task.immediate { await lists.first { _ in true } }
        reader.cancel()
        let pulled = await reader.value
        let schedules = await session.scheduled(2)
        unsafe Disk.report(in: context) { _ in
            Issue.record("Read a change after the list ended")
            return .listed
        }
        expectNoDifference(pulled, nil)
        expectNoDifference(opening, changes.isEmpty ? nil : [])
        expectNoDifference(schedules, [true, false])
        extendLifetime(lists)
    }

    // --- [REQUESTS]

    @Test func aPathResolvesToItsDiskOrNamesWhatIsMissing() throws {
        let path = URL(filePath: "/Volumes/Work/folder/file")
        let id = Disk.ID.volume(URL(filePath: "/Volumes/Work/folder/file", directoryHint: .isDirectory))
        var record = Record("disk4s1")
        record.values = nil
        let unreadable = FakeSession(finding: { [record] _ in record }).arbitration()
        expectNoDifference(try Disk(mountedAt: path, through: FakeSession(finding: { found in found == id ? Record("disk4s1") : nil }).arbitration()).id, .device("disk4s1"))
        #expect(throws: DiskError.unavailable) { try Disk(mountedAt: path, through: FakeSession().arbitration(isAvailable: false)) }
        #expect(throws: DiskError.absent(id)) { try Disk(mountedAt: path, through: FakeSession().arbitration()) }
        #expect(throws: DiskError.unreadable(id)) { try Disk(mountedAt: path, through: unreadable) }
    }

    @Test(arguments: [(nil, .unreadable(.device("disk4s1"))), (Record("disk4s1", media: "IOService:/disk9"), .absent(.device("disk4s1")))] as [(Record?, DiskError)])
    fileprivate func aSelectionGoneOrReplacedGetsNoRequest(current: Record?, refusal: DiskError) async throws {
        let selected = try Record("disk4s1").disk()
        await #expect(throws: refusal) {
            try await unsafe selected.arbitrate(through: FakeSession(finding: { _ in current }).arbitration()) { _, _ in Issue.record("Submitted a request for another disk") }
        }
    }

    @Test(
        arguments: [
            (kDADiskDescriptionVolumeNameKey as String, "Renamed", .success(true)), (kDADiskDescriptionMediaBSDMinorKey as String, 3, .failure(.absent(share))),
            (kDADiskDescriptionVolumeNetworkKey as String, nil, .failure(.unreadable(share)))
        ] as [(String, (any Sendable)?, Result<Bool, DiskError>)]) func aShareStaysSelectedWhileItsKindAndNumbersHold(
            key: String, value: (any Sendable)?, expected: Result<Bool, DiskError>
        ) async throws
    {
        var record = Record(at: "/Volumes/Share")
        record.values?.merge([kDADiskDescriptionVolumeKindKey as String: "smbfs", kDADiskDescriptionVolumeNetworkKey as String: true]) { _, stated in stated }
        let selected = try record.disk()
        record.values?[key] = value
        let arbitration = FakeSession(finding: { [record] _ in record }).arbitration()
        let settled = await Result { () async throws(DiskError) in
            try await unsafe selected.arbitrate(through: arbitration) { _, context in unsafe Disk.complete(in: context) { nil } }
            return true
        }
        expectNoDifference(settled, expected)
    }

    @Test(arguments: [nil, Record("disk4", whole: true)] as [Record?]) fileprivate func aWholeDiskIsLookedUpFromTheSelectionItself(whole: Record?) throws {
        let selected = try Record("disk4s1").disk()
        let (same, replaced) = (FakeSession(finding: { _ in Record("disk4s1") }), FakeSession(finding: { _ in Record("disk4s1", media: "IOService:/disk9") }))
        expectNoDifference(try selected.wholeDisk(through: same.arbitration(whole: whole))?.id, whole.map { _ in .device("disk4") })
        #expect(throws: DiskError.absent(.device("disk4s1"))) { try selected.wholeDisk(through: replaced.arbitration(whole: whole)) }
    }

    @Test(arguments: [nil, false] as [Bool?]) func aPartitionIsNeverAcceptedAsTheWholeDisk(whole: Bool?) throws {
        let selected = try Record("disk4s1").disk()
        let session = FakeSession { _ in Record("disk4s1") }
        #expect(throws: DiskError.unreadable(selected.id)) { try selected.wholeDisk(through: session.arbitration(whole: Record("disk4", whole: whole))) }
    }

    @Test func aRefusalDuringItsSubmissionIsReportedOnce() async throws {
        let submitted = Recorded<String?>()
        await #expect(throws: DiskError.refused(.device("disk4s1"), busy)) {
            try await unsafe Record("disk4s1").disk().arbitrate(through: FakeSession(finding: { _ in Record("disk4s1") }).arbitration()) { record, context in
                submitted.append(record.node)
                unsafe Disk.complete(in: context) { busy }
            }
        }
        expectNoDifference(submitted.elements, ["disk4s1"])
    }

    @Test func aRefusalThatWinsBeforeCancellationIsKept() async throws {
        let disk = try Record("disk4s1").disk()
        let arbitration = FakeSession(finding: { _ in Record("disk4s1") }).arbitration()
        let request = Task {
            try await unsafe disk.arbitrate(through: arbitration) { _, context in
                unsafe Disk.complete(in: context) { busy }
                Task.cancelCurrent()
            }
        }
        await #expect(throws: DiskError.refused(disk.id, busy)) { try await request.value }
    }

    @Test func anAnswerPastItsCancellationReachesNoLaterRequest() async throws {
        let disk = try Record("disk4s1").disk()
        let arbitration = FakeSession(finding: { _ in Record("disk4s1") }).arbitration()
        let submitted = Deferred<UInt, Never>()
        let waiting = Task { try await unsafe disk.arbitrate(through: arbitration) { _, context in submitted.resolve(UInt(bitPattern: context)) } }
        let abandoned = await submitted.wait().get()
        waiting.cancel()
        await #expect(throws: DiskError.cancelled) { try await waiting.value }
        try await unsafe disk.arbitrate(through: arbitration) { _, context in
            unsafe Disk.complete(in: UnsafeMutableRawPointer(bitPattern: abandoned)) { busy }
            unsafe Disk.complete(in: context) { nil }
        }
    }

    @Test func mountArgumentsReachTheCallInOrder() {
        var words: [String?] = []
        let arguments = ["rdonly", "noowners"]
        unsafe arguments.withMountVector { vector in words = (0...2).map { index in unsafe vector?[index].map { word in unsafe word.takeUnretainedValue() as String } } }
        expectNoDifference(words, ["rdonly", "noowners", nil])
    }

    // --- [APPROVAL]

    @Test func aCancelledApproverClosesItsSessionAndRefusesWhatComesLater() async throws {
        let session = FakeSession()
        let approving = Task { try await Disk.approve({ _ in nil }, through: session.arbitration()) }
        let disk = try Record("disk4s1", at: "/Volumes/Work").disk()
        let context = unsafe UnsafeMutableRawPointer(bitPattern: await session.context.wait().get())
        expectNoDifference(unsafe Disk.answer(in: context) { .unmount(disk) }, nil)
        expectNoDifference(unsafe Disk.answer(in: context) { nil }?.status, MachStatus(DAReturn(truncatingIfNeeded: kDAReturnError)))
        let scheduled = await session.scheduled(1)
        approving.cancel()
        try await approving.value
        expectNoDifference(unsafe Disk.answer(in: context) { .unmount(disk) }?.status, MachStatus(DAReturn(truncatingIfNeeded: kDAReturnError)))
        let rescheduled = await session.scheduled(1)
        expectNoDifference([scheduled, rescheduled], [[true], [false]])
    }

    @Test func anEjectionAsksForTheHoldersOfEveryNodeOfItsMedia() throws {
        let asked = Recorded<FilePath>()
        let inquiry = Disk.Approval.Inquiry(
            media: { name in [[kIOBSDNameKey: name, kIOBSDMajorKey: 1, kIOBSDMinorKey: 2], [kIOBSDNameKey: "disk4s1"], [kIOBSDNameKey: "disk4s1"]] },
            processes: { scope throws(Errno) in
                switch scope {
                case .opening(let path, false, false): asked.append(path)
                default: throw .invalidArgument
                }
                return [peer, peer, outsider, archive]
            }, current: { own }, name: { _ in nil })
        let disk = try Record("disk4", whole: true).disk()
        expectNoDifference(try inquiry.holders(of: .eject(disk)), [peer, outsider, archive])
        expectNoDifference(asked.elements, ["/dev/disk4", "/dev/rdisk4", "/dev/disk4s1", "/dev/rdisk4s1"])
        let replaced = Disk.Approval.Inquiry(media: { name in [[kIOBSDNameKey: name, kIOBSDMajorKey: 1, kIOBSDMinorKey: 3]] })
        #expect(throws: Errno.noSuchAddressOrDevice) { try replaced.holders(of: .eject(disk)) }
    }

    @Test(
        arguments: [
            (.success([outsider]), nil, nil), (.success([peer, outsider]), kDAReturnBusy, "Finder"), (.success([own]), kDAReturnBusy, nil),
            (.success([peer, outsider, archive, peer]), kDAReturnBusy, "Archive, Finder"), (.failure(.ioError), kDAReturnError, Errno.ioError.description)
        ] as [(Result<[ProcessInstance], Errno>, Int?, String?)]) func refusesToUnmountAVolumeItsOwnGroupHolds(holders: Result<[ProcessInstance], Errno>, status: Int?, explanation: String?) throws
    {
        let inquiry = Disk.Approval.Inquiry(
            media: { _ in [] },
            processes: { scope throws(Errno) in
                switch scope {
                case .group(own): [own, peer, archive]
                case .opening("/Volumes/Work", true, false): try holders.get()
                default: throw .invalidArgument
                }
            }, current: { own }, name: { process in [peer: "Finder", archive: "Archive", outsider: "Other"][process] })
        let disk = try Record("disk4s1", at: "/Volumes/Work").disk()
        let refusal = inquiry.refusal(for: .unmount(disk))
        expectNoDifference(refusal?.status, status.map { code in MachStatus(DAReturn(truncatingIfNeeded: code)) })
        expectNoDifference(refusal?.explanation, explanation)
        expectNoDifference(inquiry.refusal(for: .mount(disk)), nil)
    }
}
