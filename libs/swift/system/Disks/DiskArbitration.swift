internal import CDarwin.DiskArbitration
internal import Darwin
@unsafe @preconcurrency internal import DiskArbitration
internal import Dispatch
internal import Files
public import Foundation
internal import IOKit
internal import IdentifiedCollections
public import Processes
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Disk {
    public enum Approval: Equatable, Sendable {
        case mount(Disk)
        case unmount(Disk)
        case eject(Disk)
    }

    struct Connections: Sendable {
        enum Change: Sendable {
            case present(Disk)
            case gone(Disk.ID)
            case unmounted
            case listed
        }

        private var disks: IdentifiedArrayOf<Disk> = []
        private var isListed = false

        mutating func apply(_ change: Change, mounted: () -> [URL]) -> [Disk]? {
            switch change {
            case .present(let disk): disks.updateOrAppend(disk)
            case .gone(let id): disks.remove(id: id)
            case .listed: isListed = true
            case .unmounted:
                let paths = Set(mounted().map(\.filePath))
                disks.removeAll { disk in
                    switch disk.id {
                    case .device: false
                    case .volume(let url): !paths.contains(url.filePath)
                    }
                }
            }
            return isListed ? disks.elements : nil
        }
    }
}

@safe private actor Session<Request: Sendable, Answer: Sendable> {
    private let native: DASession
    private let queue = DispatchSerialQueue(label: String(reflecting: Request.self))
    private let answer: @Sendable (Request) -> Answer

    private init(_ native: DASession, _ answer: @escaping @Sendable (Request) -> Answer) { (self.native, self.answer) = (native, answer) }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    static func open(_ answer: @escaping @Sendable (Request) -> Answer, _ register: (DASession, UnsafeMutableRawPointer) throws(DiskError) -> Void) throws(DiskError) -> Session {
        switch DASessionCreate(nil) {
        case nil: throw .unavailable
        case let native?:
            let session = Session(native, answer)
            try unsafe register(native, Unmanaged.passUnretained(session).toOpaque())
            DASessionSetDispatchQueue(native, session.queue)
            return session
        }
    }

    nonisolated func close() { queue.async { [self] in assumeIsolated { session in DASessionSetDispatchQueue(session.native, nil) } } }

    @discardableResult static func ask(_ request: Request, in context: UnsafeMutableRawPointer?) -> Answer? {
        unsafe context.map { context in unsafe Unmanaged<Session>.fromOpaque(context).takeUnretainedValue().answer(request) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Disk {
    init?(_ native: DADisk) {
        let node = unsafe DADiskGetBSDName(native).map { name in unsafe String(cString: name) }
        self.init(node: node, Fields(values: DADiskCopyDescription(native) as? [String: Any] ?? [:]))
    }

    // --- [OBSERVATION]

    public static func connected() throws(DiskError) -> AsyncStream<[Disk]> {
        let (lists, continuation) = AsyncStream<[Disk]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let held = Mutex(Connections())
        let update: @Sendable (Connections.Change) -> Void = { change in
            let list = held.withLock { held in held.apply(change) { FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? [] } }
            switch list {
            case let disks?: continuation.yield(disks)
            case nil: ()
            }
        }
        let session = try unsafe Session.open(update) { session, context throws(DiskError) in
            unsafe DARegisterDiskListCompleteCallback(session, { context in unsafe Session<Connections.Change, Void>.ask(.listed, in: context) }, context)
            unsafe DARegisterDiskAppearedCallback(session, nil, { disk, context in unsafe Session<Connections.Change, Void>.ask(.init(present: disk), in: context) }, context)
            unsafe DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, context in unsafe Session<Connections.Change, Void>.ask(.init(present: disk), in: context) }, context)
            unsafe DARegisterDiskDisappearedCallback(session, nil, { disk, context in unsafe Session<Connections.Change, Void>.ask(.init(gone: disk), in: context) }, context)
        }
        continuation.onTermination = { _ in session.close() }
        return lists
    }

    // --- [APPROVAL]

    public static func approve(_ decide: @escaping @Sendable (Approval) -> Refusal? = \.refusalWhileHeld) async throws(DiskError) {
        let (end, continuation) = AsyncStream<Void>.makeStream()
        let session = try unsafe Session.open(decide) { session, context throws(DiskError) in
            unsafe DARegisterDiskMountApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(from: Disk(disk).map(Approval.mount), in: context) }, context)
            unsafe DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(from: Disk(disk).map(Approval.unmount), in: context) }, context)
            unsafe DARegisterDiskEjectApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(from: Disk(disk).map(Approval.eject), in: context) }, context)
        }
        continuation.onTermination = { _ in session.close() }
        _ = await end.first { _ in true }
    }

    private static func dissenter(from approval: Approval?, in context: UnsafeMutableRawPointer?) -> Unmanaged<DADissenter>? {
        let refusal: Refusal? = approval.flatMap { approval in unsafe Session<Approval, Refusal?>.ask(approval, in: context).flatMap(\.self) }
        return unsafe refusal.map { refusal in unsafe Unmanaged.passRetained(DADissenterCreate(nil, refusal.status.code, refusal.explanation as CFString?)) }
    }

    // --- [ARBITRATION]

    public func mount(at folder: URL? = nil, wholeDisk: Bool = false, followingLinks: Bool = true, arguments: [String] = []) async throws(DiskError) {
        let options = DADiskMountOptions((wholeDisk ? kDADiskMountOptionWhole : kDADiskMountOptionDefault) | (followingLinks ? 0 : kDADiskMountOptionNoFollow))
        let words = arguments.map { argument in argument as CFString }
        try await unsafe arbitrate { disk, callback, context in
            var list: [Unmanaged<CFString>?] = unsafe words.map { word -> Unmanaged<CFString>? in unsafe Unmanaged.passUnretained(word) } + [nil]
            list.withUnsafeMutableBufferPointer { list in unsafe DADiskMountWithArguments(disk, folder as CFURL?, options, callback, context, list.baseAddress) }
        }
    }

    public func rename(to name: String) async throws(DiskError) {
        try await unsafe arbitrate { disk, callback, context in unsafe DADiskRename(disk, name as CFString, DADiskRenameOptions(kDADiskRenameOptionDefault), callback, context) }
    }

    public func unmount(wholeDisk: Bool = false, force: Bool = false) async throws(DiskError) {
        let options = DADiskUnmountOptions((wholeDisk ? kDADiskUnmountOptionWhole : kDADiskUnmountOptionDefault) | (force ? kDADiskUnmountOptionForce : 0))
        try await unsafe arbitrate { disk, callback, context in unsafe DADiskUnmount(disk, options, callback, context) }
    }

    public func eject() async throws(DiskError) { try await unsafe arbitrate { disk, callback, context in unsafe DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), callback, context) } }

    private func arbitrate(_ request: (DADisk, DADiskMountCallback, UnsafeMutableRawPointer) -> Void) async throws(DiskError) {
        let (outcomes, continuation) = AsyncStream<Refusal?>.makeStream()
        let answer: @Sendable (Refusal?) -> Void = { refusal in continuation.yield(refusal) }
        let session = try unsafe Session.open(answer) { session, context throws(DiskError) in
            switch native(in: session) {
            case nil: throw .absent(id)
            case let disk?: unsafe request(disk, { _, dissenter, context in unsafe Session<Refusal?, Void>.ask(dissenter.map(Refusal.init), in: context) }, context)
            }
        }
        continuation.onTermination = { _ in session.close() }
        switch await outcomes.first(where: { _ in true }) {
        case nil: throw .cancelled
        case let refusal??: throw .refused(id, refusal)
        case .some(nil): ()
        }
    }

    private func native(in session: DASession) -> DADisk? {
        switch id {
        case .device(let name): unsafe DADiskCreateFromBSDName(nil, session, name)
        case .volume(let url): DADiskCreateFromVolumePath(nil, session, url as CFURL)
        }
    }

    // --- [HOLDERS]

    fileprivate func deviceNodes() throws(Errno) -> [FilePath] {
        switch id {
        case .volume: return []
        case .device(let name):
            let media = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
            defer { _ = IOObjectRelease(media) }
            var iterator = io_iterator_t()
            switch unsafe IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) {
            case KERN_SUCCESS:
                defer { _ = IOObjectRelease(iterator) }
                let parts = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.lazy.prefix { entry in entry != IO_OBJECT_NULL }.compactMap { entry -> String? in
                    defer { _ = IOObjectRelease(entry) }
                    return unsafe IORegistryEntryCreateCFProperty(entry, kIOBSDNameKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                }
                let devices = FilePath(_PATH_DEV)
                let names: [String] = [name] + parts
                return names.flatMap { name in [devices.appending(name), devices.appending("r\(name)")] }
            default: throw Errno(rawValue: ENXIO)
            }
        }
    }
}

extension Disk.Connections.Change {
    fileprivate init(present disk: DADisk) { self = Disk(disk).map(Self.present) ?? .unmounted }

    fileprivate init(gone disk: DADisk) { self = Disk(disk).map { disk in Self.gone(disk.id) } ?? .unmounted }
}

extension Disk.Approval {
    public func holders() throws(Errno) -> [ProcessInstance] {
        switch self {
        case .mount: []
        case .unmount(let disk): try disk.volume.path.map { url throws(Errno) in try ProcessInstance.all(in: .opening(url.filePath, isVolume: true, countingWatchers: false)) } ?? []
        case .eject(let disk): try disk.deviceNodes().map { node throws(Errno) in try ProcessInstance.all(in: .opening(node, countingWatchers: false)) }.flatMap(\.self)
        }
    }

    public var refusalWhileHeld: Disk.Refusal? {
        do throws(Errno) {
            let holders = try holders()
            let held: Set<ProcessInstance> = holders.isEmpty ? [] : Set(try ProcessInstance.all(in: .group(of: .current()))).intersection(holders)
            let names = Set(held.lazy.compactMap { process in ProcessInstance.name(of: process.pid) }).sorted()
            return held.isEmpty ? nil : Disk.Refusal(status: MachStatus(kern_return_t(truncatingIfNeeded: kDAReturnBusy)), explanation: names.joined(separator: ", "))
        } catch { return Disk.Refusal(status: MachStatus(kern_return_t(truncatingIfNeeded: kDAReturnError)), explanation: error.description) }
    }
}

extension Disk.Refusal {
    init(_ dissenter: DADissenter) {
        let process = DADissenterGetProcessID(dissenter)
        self.init(
            status: MachStatus(DADissenterGetStatus(dissenter)), explanation: DADissenterGetStatusString(dissenter).map { explanation in explanation as String }, process: process > 0 ? process : nil)
    }
}
