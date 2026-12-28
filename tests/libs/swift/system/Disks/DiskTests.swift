internal import Concurrency
internal import CustomDump
internal import DiskArbitration
internal import Files
internal import Foundation
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Disks

// --- [TESTS] ---------------------------------------------------------------------------

private func disk(_ node: String? = nil, at path: String? = nil, named name: String = "Work") throws -> Disk {
    let values: [String: Any?] = [kDADiskDescriptionVolumeNameKey as String: name, kDADiskDescriptionVolumePathKey as String: path.map { URL(filePath: $0, directoryHint: .isDirectory) }]
    return try #require(Disk(node: node, Disk.Fields(values: values.compactMapValues(\.self))))
}

@Suite(.timeLimit(.minutes(1))) struct DiskTests {
    @Test func readsEachFactInTheTypeDiskArbitrationStatesItIn() throws {
        let identifier = "0D3F0B1E-58A6-4E6A-9C2B-1D8D5A0E7C11"
        let uuid: CFUUID = try #require(CFUUIDCreateFromString(nil, identifier as CFString))
        let values: [String: Any] = [
            kDADiskDescriptionVolumeUUIDKey as String: uuid, kDADiskDescriptionVolumeMountableKey as String: true as NSNumber, kDADiskDescriptionMediaSizeKey as String: 5_000_000_000 as NSNumber,
            kDADiskDescriptionMediaUUIDKey as String: "no identifier"
        ]
        let disk = try #require(Disk(node: "disk4s1", Disk.Fields(values: values)))
        expectNoDifference(disk.id, .device("disk4s1"))
        #expect(disk.volume.uuid == UUID(uuidString: identifier))
        expectNoDifference(disk.volume.isMountable, true)
        expectNoDifference(disk.media.size, 5_000_000_000)
        expectNoDifference(disk.media.uuid, nil)
        expectNoDifference(Disk(node: nil, Disk.Fields(values: values)), nil)
    }

    @Test func listsNothingBeforeTheListIsWholeAndForgetsAShareOnceItIsUnmounted() throws {
        let (drive, share, other) = (try disk("disk4s1"), try disk(at: "/Volumes/Share"), try disk(at: "/Volumes/Other"))
        let renamed = try disk("disk4s1", named: "Archive")
        let changes: [Disk.Connections.Change] = [.present(drive), .present(share), .listed, .present(other), .present(renamed), .unmounted, .gone(.device("disk4s1"))]
        var connections = Disk.Connections()
        let lists = changes.map { change in connections.apply(change) { [URL(filePath: "/Volumes/Other")] } }
        expectNoDifference(lists, [nil, nil, [drive, share], [drive, share, other], [renamed, share, other], [renamed, other], [other]])
    }

    @Test func aRefusalStatesItsReasonAndTheProcessBehindIt() {
        let refusal = Disk.Refusal(DADissenterCreate(nil, DAReturn(truncatingIfNeeded: kDAReturnBusy), "held by Finder" as CFString))
        #expect(refusal.status == MachStatus(DAReturn(truncatingIfNeeded: kDAReturnBusy)))
        expectNoDifference(refusal.explanation, "held by Finder")
        #expect(Disk.Refusal(status: refusal.status, explanation: "held by Finder", process: 7).description == "held by Finder (process 7)")
    }

    @Test(.temporaryFolder) func refusesToUnmountAVolumeThisProcessHoldsAndAllowsAMount() throws {
        let folder = try TemporaryFolder.current.path
        let volume = try #require(try folder.url.resourceValues(forKeys: [.volumeURLKey]).volume)
        let approval = Disk.Approval.unmount(try disk(at: volume.path(percentEncoded: false)))
        let file = OwnedFileDescriptor(try FileDescriptor.open(folder.appending("held"), .writeOnly, options: [.create, .closeOnExec], permissions: .ownerReadWrite))
        try file.descriptor.writeAll(Data("held".utf8))
        #expect(try approval.holders().contains(.current()))
        #expect(approval.refusalWhileHeld?.status == MachStatus(DAReturn(truncatingIfNeeded: kDAReturnBusy)))
        #expect(Disk.Approval.mount(try disk(at: "/Volumes/Share")).refusalWhileHeld == nil)
    }

    @Test func aVolumeThatIsNotMountedIsAbsentAndTheStartupVolumeIsListed() async throws {
        let absent = try disk(at: "/Volumes/No volume")
        await #expect(throws: DiskError.absent(absent.id)) { try await absent.rename(to: "Work") }
        let connected = try #require(await Task.withDeadline(in: .seconds(30)) { () throws(DiskError) in try await Disk.connected().first { _ in true } })
        expectNoDifference(connected?.contains { disk in disk.volume.path?.filePath == "/" }, true)
    }
}
