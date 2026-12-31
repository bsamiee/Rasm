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
        private var disks: IdentifiedArrayOf<Disk> = []
        private var isListed = false

        mutating func apply(_ change: Change, mounted: Set<Disk.ID>? = nil) -> [Disk]? {
            let isChanged =
                switch change {
                case .appeared(let disk), .changed(let disk, _): disks[id: disk.id] != disk && disks.updateOrAppend(disk) != disk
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
            var media: (String) throws(Errno) -> [[String: Any]] = { name throws(Errno) in try Disk.media(named: name) }
            var processes: (ProcessInstance.Scope) throws(Errno) -> [ProcessInstance] = { scope throws(Errno) in try ProcessInstance.all(in: scope) }
            var current: () throws(Errno) -> ProcessInstance = { () throws(Errno) in try ProcessInstance.current() }
            var name: (ProcessInstance) -> String? = { process in try? process.read { ProcessInstance.name(of: process.pid) } }
        }

        public func holders() throws(Errno) -> [ProcessInstance] { try Inquiry().holders(of: self) }

        public var refusalWhileHeld: Refusal? { Inquiry().refusal(for: self) }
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

    fileprivate static let observers = CallbackRegistry<(isObserved: Bool, receive: @Sendable (Change) -> Void)>()
    fileprivate static let approvers = CallbackRegistry<@Sendable (Approval) -> Refusal?>()
    fileprivate static let completions = CallbackRegistry<@Sendable (Refusal?) -> Void>()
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

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated func close() {
        retire()
        queue.async { [self] in assumeIsolated { session in session.stop() } }
    }

    private func stop() { unschedule.take()?() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Disk {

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
        return try arbitration.whole(arbitration.confirmed(self, in: native)).map { handle throws(DiskError) -> Disk in try arbitration.disk(handle, of: id) }
    }

    // --- [OBSERVATION]

    public static func connected(observing observe: (@Sendable (Change) -> Void)? = nil) throws(DiskError) -> AsyncStream<[Disk]> {
        try connected(observing: observe, through: system) { FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) }
    }

    static func connected<Native, Handle>(
        observing observe: (@Sendable (Change) -> Void)?, through arbitration: Arbitration<Native, Handle>, mounted: @escaping @Sendable () -> [URL]?
    ) throws(DiskError) -> AsyncStream<[Disk]> {
        let connections = Mutex(Connections())
        let (lists, list) = AsyncStream<[Disk]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receive = { @Sendable (change: Change) in
            let (volumes, reported): (Set<ID>?, [Change]) =
                switch change {
                case .disappeared(nil):
                    mounted().map { (urls: [URL]) -> (Set<ID>?, [Change]) in (Set(urls.compactMap { url in ID(node: nil, mountedAt: url) }), [change]) } ?? (nil, [change, .enumerationFailed])
                case .appeared, .changed, .disappeared, .listed, .unreadable, .enumerationFailed: (nil, [change])
                }
            reported.forEach { change in observe?(change) }
            switch connections.withLock({ connections in connections.apply(change, mounted: volumes) }) {
            case let disks?: list.yield(disks)
            case nil: ()
            }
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
        list.onTermination = { _ in session?.close() }
        return lists
    }

    static func report(in context: UnsafeMutableRawPointer?, _ read: (Bool) -> Change) {
        let observer = unsafe observers[context]
        observer?.receive(read(observer?.isObserved == true))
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
                    return try arbitration.open(on: queue, retiring: registration.cancel) { native throws(DiskError) in
                        let handle = try arbitration.confirmed(self, in: native)
                        let claimed = unsafe isClaimable.exchange(false, ordering: .relaxed) ? submit : nil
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
            _ = isClaimable.exchange(false, ordering: .relaxed)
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
}

extension Disk.Arbitration {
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

    // --- [EVENTS]

    func disk(_ handle: Handle) -> Disk? {
        var fields = Disk.Fields(values: description(handle) ?? [:])
        return Disk(node: node(handle), &fields)
    }

    func appeared(_ handle: Handle) -> Disk.Change { disk(handle).map(Disk.Change.appeared) ?? .unreadable(Disk.ID(node: node(handle), mountedAt: nil)) }

    func changed(_ handle: Handle, keys: [String], isObserved: Bool) -> Disk.Change {
        let node = node(handle)
        var fields = Disk.Fields(values: description(handle) ?? [:], observed: isObserved ? Set(keys) : [])
        return Disk(node: node, &fields).map { disk in .changed(disk, fields: keys.compactMap { key in fields.paths[key] }) } ?? .unreadable(Disk.ID(node: node, mountedAt: nil))
    }

    func disappeared(_ handle: Handle) -> Disk.Change {
        .disappeared(Disk.ID(node: node(handle), mountedAt: nil) ?? Disk.ID(node: nil, mountedAt: description(handle)?[kDADiskDescriptionVolumePathKey as String] as? URL))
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

// --- [HOLDERS]

extension Disk.Approval.Inquiry {
    func holders(of approval: Disk.Approval) throws(Errno) -> [ProcessInstance] {
        let scopes: [ProcessInstance.Scope] =
            switch approval {
            case .mount: []
            case .unmount(let disk): [.opening(try Errno.require(disk.volume.path?.mountPoint, or: .invalidArgument), isVolume: true, countingWatchers: false)]
            case .eject(let disk): try deviceNodes(of: disk).map { node in .opening(node, countingWatchers: false) }
            }
        return try scopes.map(processes).reduce(into: IdentifiedArray<ProcessInstance, ProcessInstance>(id: \.self)) { found, holders in found.append(contentsOf: holders) }.elements
    }

    func refusal(for approval: Disk.Approval) -> Disk.Refusal? {
        do throws(Errno) {
            let holders = try holders(of: approval)
            let held: Set<ProcessInstance> = holders.isEmpty ? [] : Set(try processes(.group(of: current()))).intersection(holders)
            let names = Set(held.compactMap(name)).sorted()
            return held.isEmpty ? nil : Disk.Refusal(kDAReturnBusy, explanation: names.isEmpty ? nil : names.joined(separator: ", "))
        } catch { return Disk.Refusal(kDAReturnError, explanation: error.description) }
    }

    private func deviceNodes(of disk: Disk) throws(Errno) -> [FilePath] {
        let name = disk.id.description
        let entries = try media(name)
        let root = entries.first ?? [:]
        let isSame =
            (root[kIOBSDNameKey] as? String, root[kIOBSDMajorKey] as? Int, root[kIOBSDMinorKey] as? Int) == (name, disk.media.major, disk.media.minor)
            && disk.media.uuid.map { uuid in root[kIOMediaUUIDKey] as? String == uuid.uuidString } ?? true
        try Errno.require(isSame, .noSuchAddressOrDevice)
        let parts = Set(entries.compactMap { entry in entry[kIOBSDNameKey] as? String }).subtracting([name]).sorted()
        let devices = FilePath(_PATH_DEV)
        return ([name] + parts).flatMap { name in [devices.appending(name), devices.appending("r\(name)")] }
    }
}

extension Disk {
    fileprivate static func media(named name: String) throws(Errno) -> [[String: Any]] {
        func properties(of entry: io_registry_entry_t) -> [String: Any]? {
            var copied: Unmanaged<CFMutableDictionary>?
            return unsafe IORegistryEntryCreateCFProperties(entry, &copied, kCFAllocatorDefault, 0) == KERN_SUCCESS ? copied?.takeRetainedValue() as? [String: Any] : nil
        }
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        try Errno.require(root != IO_OBJECT_NULL, .noSuchAddressOrDevice)
        defer { _ = IOObjectRelease(root) }
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let status = unsafe IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
        try Errno.require(status == KERN_SUCCESS, status == kIOReturnNoMemory ? .noMemory : .ioError)
        defer { _ = IOObjectRelease(iterator) }
        let parts = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.lazy.prefix { entry in entry != IO_OBJECT_NULL }.compactMap { entry -> [String: Any]? in
            defer { _ = IOObjectRelease(entry) }
            return unsafe IOObjectConformsTo(entry, kIOMediaClass) == 0 ? nil : properties(of: entry)
        }
        let media = [properties(of: root)].compactMap(\.self) + parts
        try Errno.require(IOIteratorIsValid(iterator) != 0, .ioError)
        return media
    }
}

// --- [DISSENT]

extension Disk.Refusal {
    fileprivate init(_ code: Int, explanation: String? = nil) { self.init(status: MachStatus(DAReturn(truncatingIfNeeded: code)), explanation: explanation) }

    fileprivate init(_ dissenter: DADissenter) {
        self.init(status: MachStatus(DADissenterGetStatus(dissenter)), explanation: DADissenterGetStatusString(dissenter) as String?, reporting: DADissenterGetProcessID(dissenter))
    }
}

// --- [BINDINGS]

extension Disk {
    fileprivate static var system: Arbitration<DASession, DADisk> {
        unsafe Arbitration(
            create: { DASessionCreate(nil) }, schedule: { session, queue in DASessionSetDispatchQueue(session, queue) },
            observe: { session, context in
                unsafe DARegisterDiskListCompleteCallback(session, { context in unsafe Disk.report(in: context) { _ in .listed } }, context)
                unsafe DARegisterDiskDescriptionChangedCallback(
                    session, nil, nil, { disk, keys, context in unsafe Disk.report(in: context) { isObserved in Disk.system.changed(disk, keys: keys as? [String] ?? [], isObserved: isObserved) } },
                    context)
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
