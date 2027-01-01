internal import CDarwin.DiskArbitration
internal import Concurrency
internal import Darwin
@unsafe @preconcurrency internal import DiskArbitration
internal import Dispatch
internal import Encoding
public import Foundation
internal import IOKit
internal import IOKit.storage
internal import IdentifiedCollections
public import Processes
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Disk {
    public enum Change: Sendable {
        case appeared(Disk)
        case changed(Disk, fields: [any PartialKeyPath<Disk> & Sendable])
        case disappeared(Disk.ID?)
        case listed
        case unreadable(Disk.ID?)
        case enumerationFailed
    }

    struct Connections: Sendable {
        fileprivate private(set) var disks: IdentifiedArrayOf<Disk> = []
        private var isListed = false

        mutating func apply(_ change: Change, mounted: Set<Disk.ID>? = nil) -> [Disk]? {
            let isChanged =
                switch change {
                case .appeared(let disk), .changed(let disk, _): disks.updateOrAppend(disk) != disk
                case .disappeared(let id?): disks.remove(id: id) != nil
                case .disappeared(nil): mounted.map { mounted in retain(mounted) } ?? false
                case .listed: !exchange(&isListed, with: true)
                case .unreadable, .enumerationFailed: false
                }
            return isListed && isChanged ? disks.elements : nil
        }

        private mutating func retain(_ mounted: Set<Disk.ID>) -> Bool {
            let count = disks.count
            disks.removeAll { disk in
                switch disk.id {
                case .device: false
                case .volume: !mounted.contains(disk.id)
                }
            }
            return disks.count < count
        }
    }

    public enum Approval: Equatable, Sendable {
        case mount(Disk)
        case unmount(Disk)
        case eject(Disk)

        struct Inquiry {
            var media: (String) throws(Errno) -> [[String: Any]] = Disk.media(named:)
            var processes: (ProcessInstance.Scope) throws(Errno) -> [ProcessInstance] = { scope throws(Errno) in try ProcessInstance.all(in: scope) }
            var current: () throws(Errno) -> ProcessInstance = ProcessInstance.current
            var name: (ProcessInstance) -> String? = { process in try? process.read { ProcessInstance.name(of: process.pid) } }
        }

        public var refusalWhileHeld: Refusal? { Inquiry().refusal(for: self) }

        public func holders() throws(Errno) -> [ProcessInstance] { try Inquiry().holders(of: self) }
    }

    @safe struct Arbitration<Native, Handle>: Sendable {
        let create: @Sendable () -> sending Native?
        let schedule: @Sendable (Native, DispatchQueue?) -> Void
        let observe: @Sendable (Native, UnsafeMutableRawPointer?) -> Void
        let approve: @Sendable (Native, UnsafeMutableRawPointer?) -> Void

        let lookup: @Sendable (Native, Disk.ID) -> Handle?
        let node: @Sendable (Handle) -> String?
        let description: @Sendable (Handle) -> [String: Any]?
        let whole: @Sendable (Handle) -> Handle?
    }
}

extension Disk.Approval.Inquiry {
    func holders(of approval: Disk.Approval) throws(Errno) -> [ProcessInstance] {
        let scopes: [ProcessInstance.Scope] =
            switch approval {
            case .mount: []
            case .unmount(let disk): [.opening(try Errno.require(disk.volume.path?.mountPoint, or: .invalidArgument), isVolume: true, countingWatchers: false)]
            case .eject(let disk): try deviceNodes(of: disk).map { node in .opening(node, countingWatchers: false) }
            }
        return IdentifiedArray(try scopes.map(processes).joined(), id: \.self, uniquingIDsWith: { first, _ in first }).elements
    }

    func refusal(for approval: Disk.Approval) -> Disk.Refusal? {
        do throws(Errno) {
            let holders = try holders(of: approval)
            let held: Set<ProcessInstance> = holders.isEmpty ? [] : Set(try processes(.group(of: current()))).intersection(holders)
            let names = Set(held.compactMap(name).filter { !$0.isEmpty }).sorted()
            return held.isEmpty ? nil : Disk.Refusal(kDAReturnBusy, explanation: names.isEmpty ? nil : names.joined(separator: ", "))
        } catch { return Disk.Refusal(kDAReturnError, explanation: error.description) }
    }

    private func deviceNodes(of disk: Disk) throws(Errno) -> [FilePath] {
        let name = try Errno.require(disk.media.deviceNode, or: .noSuchAddressOrDevice)
        try Errno.require(!name.isEmpty && disk.id == .device(name) && disk.media.major != nil && disk.media.minor != nil, .noSuchAddressOrDevice)
        let entries = try media(name)
        let root = try Errno.require(entries.first, or: .noSuchAddressOrDevice)
        let uuid = (root[kIOMediaUUIDKey] as? String).flatMap(UUID.init(uuidString:))
        let numbers = (root[kIOBSDMajorKey].flatMap { decodedProperty($0, as: Int.self) }, root[kIOBSDMinorKey].flatMap { decodedProperty($0, as: Int.self) })
        try Errno.require(root[kIOBSDNameKey] as? String == name && numbers == (disk.media.major, disk.media.minor) && (disk.media.uuid == nil || disk.media.uuid == uuid), .noSuchAddressOrDevice)
        let parts = try entries.map { entry throws(Errno) in try Errno.require((entry[kIOBSDNameKey] as? String).flatMap { $0.isEmpty ? nil : $0 }, or: .ioError) }
        let devices = FilePath(_PATH_DEV)
        return IdentifiedArray(parts, id: \.self, uniquingIDsWith: { first, _ in first }).flatMap { name in [devices.appending(name), devices.appending("r\(name)")] }
    }
}

extension Disk.Arbitration {

    // --- [EVENTS]

    func disk(_ handle: Handle) -> Disk? {
        var fields = Disk.Fields(values: description(handle) ?? [:])
        return Disk(node: node(handle), &fields)
    }

    func appeared(_ handle: Handle) -> Disk.Change {
        let node = node(handle)
        var fields = Disk.Fields(values: description(handle) ?? [:])
        return Disk(node: node, &fields).map(Disk.Change.appeared) ?? .unreadable(Disk.ID(node: node, mountedAt: nil))
    }

    func changed(_ handle: Handle, keys: [String]?, isObserved: Bool) -> Disk.Change {
        let node = node(handle)
        var fields = Disk.Fields(values: description(handle) ?? [:], observed: Set(keys ?? []), paths: isObserved ? [:] : nil)
        return switch (keys, Disk(node: node, &fields)) {
        case (let keys?, let disk?): .changed(disk, fields: fields.paths.map { paths in keys.compactMap { paths[$0] } } ?? [])
        default: .unreadable(Disk.ID(node: node, mountedAt: fields.values[kDADiskDescriptionVolumePathKey as String] as? URL))
        }
    }

    func disappeared(_ handle: Handle) -> Disk.Change {
        .disappeared(Disk.ID(node: node(handle), mountedAt: nil) ?? Disk.ID(node: nil, mountedAt: description(handle)?[kDADiskDescriptionVolumePathKey as String] as? URL))
    }

    // --- [SESSIONS]

    fileprivate func open(on queue: DispatchSerialQueue, retiring retire: @escaping @Sendable () -> Void, _ prepare: @Sendable (Native) throws(DiskError) -> Bool) throws(DiskError) -> Session? {
        let native = try DiskError.require(create(), or: .unavailable)
        return try prepare(native) ? Session(native, on: queue, schedule: schedule, retiring: retire) : nil
    }

    fileprivate func handle(of id: Disk.ID, in native: Native) throws(DiskError) -> Handle {
        switch (lookup(native, id), id) {
        case (let handle?, _): handle
        case (nil, .device): throw .unreadable(id)
        case (nil, .volume): throw .absent(id)
        }
    }

    fileprivate func disk(_ handle: Handle, of id: Disk.ID) throws(DiskError) -> Disk { try DiskError.require(disk(handle), or: .unreadable(id)) }

    fileprivate func confirmed(_ disk: Disk, in native: Native) throws(DiskError) -> Handle {
        let handle = try handle(of: disk.id, in: native)
        try disk.confirm(self.disk(handle, of: disk.id))
        return handle
    }
}

private actor Session {
    private let queue: DispatchSerialQueue
    private let retire: @Sendable () -> Void
    private var unschedule: (() -> Void)?

    init<Native>(_ native: sending Native, on queue: DispatchSerialQueue, schedule: @escaping @Sendable (Native, DispatchQueue?) -> Void, retiring retire: @escaping @Sendable () -> Void) {
        (self.queue, self.retire) = (queue, retire)
        schedule(native, queue)
        unschedule = { schedule(native, nil) }
    }

    isolated deinit { unschedule.take()?() }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated func close() {
        retire()
        queue.async { [self] in assumeIsolated { session in session.unschedule.take()?() } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Disk {
    fileprivate static let observers = CallbackRegistry<(isObserved: Bool, receive: @Sendable (Change) -> Void)>()
    fileprivate static let approvers = CallbackRegistry<@Sendable (Approval) -> Refusal?>()
    fileprivate static let completions = CallbackRegistry<@Sendable (Refusal?) -> Void>()

    // --- [LOOKUP]

    public init(mountedAt path: URL) throws(DiskError) { try self.init(mountedAt: path, through: Self.system) }

    init<Native, Handle>(mountedAt path: URL, through arbitration: Arbitration<Native, Handle>) throws(DiskError) {
        let id = try DiskError.require(ID(node: nil, mountedAt: path), or: .invalidPath(path))
        let native = try DiskError.require(arbitration.create(), or: .unavailable)
        self = try arbitration.disk(arbitration.handle(of: id, in: native), of: id)
    }

    public func wholeDisk() throws(DiskError) -> Disk? { try wholeDisk(through: Self.system) }

    func wholeDisk<Native, Handle>(through arbitration: Arbitration<Native, Handle>) throws(DiskError) -> Disk? {
        let native = try DiskError.require(arbitration.create(), or: .unavailable)
        return try arbitration.whole(arbitration.confirmed(self, in: native)).map { handle throws(DiskError) -> Disk in
            let whole = try arbitration.disk(handle, of: id)
            try DiskError.require(whole.media.isWhole == true, .unreadable(id))
            switch whole.id {
            case id: try confirm(whole)
            default: break
            }
            return whole
        }
    }

    // --- [OBSERVATION]

    public static func connected(observing observe: (@Sendable (Change) -> Void)? = nil) throws(DiskError) -> AsyncStream<[Disk]> {
        try connected(observing: observe, through: system) { FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) }
    }

    static func connected<Native, Handle>(
        observing observe: (@Sendable (Change) -> Void)?, through arbitration: Arbitration<Native, Handle>, mounted: @escaping @Sendable () -> [URL]?
    ) throws(DiskError) -> AsyncStream<[Disk]> {
        let pending = Mutex((connections: Connections(), opening: [Disk]?.none, changed: false))
        let (wakes, wake) = AsyncStream<Void>.makeStream()
        let receive = { @Sendable (change: Change) in
            let volumes: Set<ID>? =
                switch change {
                case .disappeared(nil):
                    mounted().flatMap { urls in
                        let ids = urls.compactMap { url in ID(node: nil, mountedAt: url) }
                        return ids.count == urls.count ? Set(ids) : nil
                    }
                default: nil
                }
            observe?(change)
            switch (change, volumes) {
            case (.disappeared(nil), nil): observe?(.enumerationFailed)
            default: break
            }
            pending.withLock { state -> AsyncStream<Void>.Continuation? in
                switch (change, state.connections.apply(change, mounted: volumes)) {
                case (.listed, let first?):
                    state.opening = first
                    return wake
                case (_, .some): return exchange(&state.changed, with: true) ? nil : wake
                case (_, nil): return nil
                }
            }?.yield()
        }
        let registration = observers.register((isObserved: observe != nil, receive: receive))
        let queue = DispatchSerialQueue(label: String(reflecting: Change.self))
        let session = try queue.sync {
            Result { () throws(DiskError) in
                try arbitration.open(on: queue, retiring: registration.cancel) { native in
                    unsafe arbitration.observe(native, registration.context)
                    return true
                }
            }
        }.get()
        wake.onTermination = { _ in session?.close() }
        let turns = AsyncLock()
        return AsyncStream(
            unfolding: {
                try? await turns.withLock { () async -> [Disk]? in
                    await wakes.first(where: { _ in true }).map { _ in
                        pending.withLock { state in
                            switch state.opening.take() {
                            case let opening?: return opening
                            case nil:
                                state.changed = false
                                return state.connections.disks.elements
                            }
                        }
                    }
                }
            }, onCancel: { wake.finish() })
    }

    static func report(in context: UnsafeMutableRawPointer?, _ read: (Bool) -> Change) {
        let observer = unsafe observers[context]
        observer.map { $0.receive(read($0.isObserved)) }
    }

    // --- [ARBITRATION]

    public func mount(at folder: URL? = nil, wholeDisk: Bool = false, followingLinks: Bool = true, arguments: [String] = []) async throws(DiskError) {
        try folder.flatMap { url in url.mountPoint == nil ? DiskError.invalidPath(url) : nil }?.raise()
        let options = DADiskMountOptions((wholeDisk ? kDADiskMountOptionWhole : kDADiskMountOptionDefault) | (followingLinks ? 0 : kDADiskMountOptionNoFollow))
        try await unsafe arbitrate { disk, completed, context in
            unsafe arguments.withMountVector { vector in unsafe DADiskMountWithArguments(disk, folder as CFURL?, options, completed, context, vector) }
        }
    }

    public func rename(to name: String) async throws(DiskError) {
        try await unsafe arbitrate { disk, completed, context in unsafe DADiskRename(disk, name as CFString, DADiskRenameOptions(kDADiskRenameOptionDefault), completed, context) }
    }

    public func unmount(wholeDisk: Bool = false, force: Bool = false) async throws(DiskError) {
        let options = DADiskUnmountOptions((wholeDisk ? kDADiskUnmountOptionWhole : kDADiskUnmountOptionDefault) | (force ? kDADiskUnmountOptionForce : 0))
        try await unsafe arbitrate { disk, completed, context in unsafe DADiskUnmount(disk, options, completed, context) }
    }

    public func eject() async throws(DiskError) {
        try await unsafe arbitrate { disk, completed, context in unsafe DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), completed, context) }
    }

    private func arbitrate(_ submit: @escaping @Sendable (DADisk, DADiskMountCallback, UnsafeMutableRawPointer?) -> Void) async throws(DiskError) {
        try await unsafe arbitrate(through: Self.system) { disk, context in unsafe submit(disk, { _, dissenter, context in unsafe Disk.complete(in: context) { dissenter.map(Refusal.init) } }, context)
        }
    }

    @concurrent func arbitrate<Native, Handle>(through arbitration: Arbitration<Native, Handle>, _ submit: @escaping @Sendable (Handle, UnsafeMutableRawPointer?) -> Void) async throws(DiskError) {
        try DiskError.checkCancellation()
        let outcome = Deferred<Void, DiskError>()
        let isClaimable = Atomic(true)
        let registration = Self.completions.register { [id] refusal in outcome.resolve(with: refusal.map { refusal in .failure(.refused(id, refusal)) } ?? .success(())) }
        let queue = DispatchSerialQueue(label: String(reflecting: Refusal.self))
        try await withTaskCancellationHandler { () async throws(DiskError) in
            let session = await withTaskExecutorPreference(queue) { () -> Session? in
                do throws(DiskError) {
                    try DiskError.checkCancellation()
                    return try arbitration.open(on: queue, retiring: registration.cancel) { native throws(DiskError) in
                        try DiskError.checkCancellation()
                        let handle = try arbitration.confirmed(self, in: native)
                        let claimed = unsafe isClaimable.exchange(false, ordering: .acquiringAndReleasing) ? submit : nil
                        unsafe claimed?(handle, registration.context)
                        return !outcome.isResolved
                    }
                } catch {
                    outcome.resolve(with: .failure(error))
                    return nil
                }
            }
            defer { session?.close() }
            try await outcome.wait().get()
        } onCancel: {
            _ = isClaimable.exchange(false, ordering: .acquiringAndReleasing)
            outcome.resolve(with: .failure(.cancelled))
            registration.cancel()
        }
    }

    static func complete(in context: UnsafeMutableRawPointer?, _ read: () -> Refusal?) { unsafe completions[context]?(read()) }

    // --- [APPROVAL]

    @concurrent public static func approve(_ decide: @escaping @Sendable (Approval) -> Refusal? = \.refusalWhileHeld) async throws(DiskError) { try await approve(decide, through: system) }

    @concurrent static func approve<Native, Handle>(_ decide: @escaping @Sendable (Approval) -> Refusal?, through arbitration: Arbitration<Native, Handle>) async throws(DiskError) {
        let registration = approvers.register(decide)
        let queue = DispatchSerialQueue(label: String(reflecting: Approval.self))
        try await withTaskCancellationHandler { () async throws(DiskError) in
            let session = try await withTaskExecutorPreference(queue) { () throws(DiskError) -> Session? in
                try Task.isCancelled
                    ? nil
                    : arbitration.open(on: queue, retiring: registration.cancel) { native in
                        unsafe arbitration.approve(native, registration.context)
                        return !Task.isCancelled
                    }
            }
            defer { session?.close() }
            do { try await Task.waitForCancellation() } catch { return }
        } onCancel: {
            registration.cancel()
        }
    }

    static func answer(in context: UnsafeMutableRawPointer?, _ read: () -> Approval?) -> Refusal? {
        let decision = unsafe approvers[context].flatMap { decide in read().map(decide) }
        return decision ?? Refusal(kDAReturnError)
    }

    fileprivate static func media(named name: String) throws(Errno) -> [[String: Any]] {
        func properties(of entry: io_registry_entry_t) throws(Errno) -> [String: Any] {
            var copied: Unmanaged<CFMutableDictionary>?
            let status = unsafe IORegistryEntryCreateCFProperties(entry, &copied, kCFAllocatorDefault, 0)
            let properties = unsafe copied?.takeRetainedValue()
            try Errno.require(status == KERN_SUCCESS, status == kIOReturnNoMemory ? .noMemory : .ioError)
            return try Errno.require(properties as? [String: Any], or: .ioError)
        }
        let matching = try unsafe Errno.require(IOBSDNameMatching(kIOMainPortDefault, 0, name), or: .noMemory)
        let root = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        try Errno.require(root != IO_OBJECT_NULL, .noSuchAddressOrDevice)
        defer { _ = IOObjectRelease(root) }
        try unsafe Errno.require(IOObjectConformsTo(root, kIOMediaClass) != 0, .noSuchAddressOrDevice)
        let primary = try properties(of: root)
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let status = unsafe IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
        try Errno.require(status == KERN_SUCCESS, status == kIOReturnNoMemory ? .noMemory : .ioError)
        defer { _ = IOObjectRelease(iterator) }
        let children = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.lazy.prefix { entry in entry != IO_OBJECT_NULL }
        let media = try children.map { entry throws(Errno) -> [String: Any]? in
            defer { _ = IOObjectRelease(entry) }
            return try unsafe IOObjectConformsTo(entry, kIOMediaClass) == 0 ? nil : properties(of: entry)
        }
        try Errno.require(IOIteratorIsValid(iterator) != 0, .ioError)
        return [primary] + media.compactMap(\.self)
    }

    // --- [SYSTEM]

    fileprivate static var system: Arbitration<DASession, DADisk> {
        unsafe Arbitration(
            create: { DASessionCreate(nil) }, schedule: { session, queue in DASessionSetDispatchQueue(session, queue) },
            observe: { session, context in
                unsafe DARegisterDiskListCompleteCallback(session, { context in unsafe Disk.report(in: context) { _ in .listed } }, context)
                unsafe DARegisterDiskDescriptionChangedCallback(
                    session, nil, nil, { disk, keys, context in unsafe Disk.report(in: context) { isObserved in Disk.system.changed(disk, keys: keys as? [String], isObserved: isObserved) } }, context)
                unsafe DARegisterDiskDisappearedCallback(session, nil, { disk, context in unsafe Disk.report(in: context) { _ in Disk.system.disappeared(disk) } }, context)
                unsafe DARegisterDiskAppearedCallback(session, nil, { disk, context in unsafe Disk.report(in: context) { _ in Disk.system.appeared(disk) } }, context)
            },
            approve: { session, context in
                unsafe DARegisterDiskMountApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(to: disk, Approval.mount, in: context) }, context)
                unsafe DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(to: disk, Approval.unmount, in: context) }, context)
                unsafe DARegisterDiskEjectApprovalCallback(session, nil, { disk, context in unsafe Disk.dissenter(to: disk, Approval.eject, in: context) }, context)
            },
            lookup: { session, id in
                switch id {
                case .device(let name): unsafe DADiskCreateFromBSDName(nil, session, name)
                case .volume(let url): DADiskCreateFromVolumePath(nil, session, url as CFURL)
                }
            }, node: { disk in unsafe DADiskGetBSDName(disk).map { name in unsafe String(cString: name) } }, description: { disk in DADiskCopyDescription(disk) as? [String: Any] },
            whole: { disk in DADiskCopyWholeDisk(disk) })
    }

    private static func dissenter(to disk: DADisk, _ approval: (Disk) -> Approval, in context: UnsafeMutableRawPointer?) -> Unmanaged<DADissenter>? {
        unsafe answer(in: context) { system.disk(disk).map(approval) }.map { refusal in unsafe Unmanaged.passRetained(DADissenterCreate(nil, refusal.status.code, refusal.explanation as CFString?)) }
    }
}

extension Disk.Refusal {
    fileprivate init(_ code: Int, explanation: String? = nil) { self.init(status: MachStatus(DAReturn(truncatingIfNeeded: code)), explanation: explanation) }

    fileprivate init(_ dissenter: DADissenter) {
        self.init(status: MachStatus(DADissenterGetStatus(dissenter)), explanation: DADissenterGetStatusString(dissenter) as String?, reporting: DADissenterGetProcessID(dissenter))
    }
}

extension [String] {
    func withMountVector(_ submit: (UnsafeMutablePointer<Unmanaged<CFString>?>?) -> Void) {
        let words = map { argument in argument as CFString }
        withExtendedLifetime(words) {
            var vector: [Unmanaged<CFString>?] = unsafe words.map { word -> Unmanaged<CFString>? in unsafe Unmanaged.passUnretained(word) } + [nil]
            vector.withUnsafeMutableBufferPointer { buffer in unsafe submit(words.isEmpty ? nil : buffer.baseAddress) }
        }
    }
}
