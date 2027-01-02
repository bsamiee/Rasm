internal import CDarwin.DiskArbitration
internal import Concurrency
@unsafe @preconcurrency internal import DiskArbitration
internal import Dispatch
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import Processes
internal import Synchronization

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
            switch change {
            case .appeared(let disk), .changed(let disk, _):
                switch disks.index(id: disk.id) {
                case let index? where disks[index] == disk: return nil
                case let index?: disks[index] = disk
                case nil: disks.append(disk)
                }
            case .disappeared(let id?): return disks.remove(id: id) != nil && isListed ? disks.elements : nil
            case .disappeared(nil):
                let count = disks.count
                disks.removeAll { disk in
                    switch disk.id {
                    case .device: false
                    case .volume: mounted?.contains(disk.id) == false
                    }
                }
                return isListed && disks.count != count ? disks.elements : nil
            case .listed: return exchange(&isListed, with: true) ? nil : disks.elements
            case .unreadable, .enumerationFailed: return nil
            }
            return isListed ? disks.elements : nil
        }
    }

    public enum Approval: Hashable, Sendable {
        case mount(Disk)
        case unmount(Disk)
        case eject(Disk)

        public enum Operation: CaseIterable, Hashable, Sendable {
            case mount
            case unmount
            case eject
        }
    }

    public enum Match: Hashable, Sendable {
        case wholeMedia
        case unformattedMedia
        case mountableVolume
        case unrecognizedVolume
        case media(UUID)
        case volume(UUID)
        case id(ID)
        case transport(String)

        fileprivate var criteria: CFDictionary {
            get throws(DiskError) {
                switch self {
                case .wholeMedia: unsafe kDADiskDescriptionMatchMediaWhole.takeUnretainedValue()
                case .unformattedMedia: unsafe kDADiskDescriptionMatchMediaUnformatted.takeUnretainedValue()
                case .mountableVolume: unsafe kDADiskDescriptionMatchVolumeMountable.takeUnretainedValue()
                case .unrecognizedVolume: unsafe kDADiskDescriptionMatchVolumeUnrecognized.takeUnretainedValue()
                case .media(let uuid): [kDADiskDescriptionMediaUUIDKey as String: try DiskError.require(uuid.cfUUID, or: .unavailable)] as CFDictionary
                case .volume(let uuid): [kDADiskDescriptionVolumeUUIDKey as String: try DiskError.require(uuid.cfUUID, or: .unavailable)] as CFDictionary
                case .id(let id):
                    switch try id.target {
                    case .device(let name): [kDADiskDescriptionMediaBSDNameKey as String: name] as CFDictionary
                    case .volume(let url): [kDADiskDescriptionVolumePathKey as String: url as CFURL] as CFDictionary
                    }
                case .transport(let value): [kDADiskDescriptionDeviceProtocolKey as String: value] as CFDictionary
                }
            }
        }
    }

    @safe struct Arbitration<Native, Handle>: Sendable {
        let create: @Sendable () -> sending Native?
        let schedule: @Sendable (Native, DispatchQueue?) -> Void
        let observe: @Sendable (Native, UnsafeMutableRawPointer?) -> Void
        let approve: @Sendable (Native, UnsafeMutableRawPointer?) throws(DiskError) -> Void

        let lookup: @Sendable (Native, Disk.ID) -> Handle?
        let node: @Sendable (Handle) -> String?
        let description: @Sendable (Handle) -> [String: Any]?
        let whole: @Sendable (Handle) -> Handle?
    }
}

extension Disk.Arbitration {

    // --- [EVENTS]

    func disk(_ handle: Handle) -> Disk? {
        var fields = Disk.Fields(values: description(handle) ?? [:])
        return Disk(node: node(handle), &fields)
    }

    func appeared(_ handle: Handle) -> Disk.Change { reading(handle, keys: nil, isObserved: false) }

    func changed(_ handle: Handle, keys: [String]?, isObserved: Bool) -> Disk.Change {
        switch keys {
        case let keys?: reading(handle, keys: keys, isObserved: isObserved)
        case nil: .unreadable(identity(handle))
        }
    }

    private func reading(_ handle: Handle, keys: [String]?, isObserved: Bool) -> Disk.Change {
        let node = node(handle)
        var fields = Disk.Fields(values: description(handle) ?? [:], observed: Set(keys ?? []), paths: isObserved ? [:] : nil)
        return switch (keys, Disk(node: node, &fields)) {
        case (nil, let disk?): .appeared(disk)
        case (let keys?, let disk?): .changed(disk, fields: fields.paths.map { paths in keys.compactMap { paths[$0] } } ?? [])
        default: .unreadable(Disk.ID(node: node, mountedAt: fields.values[kDADiskDescriptionVolumePathKey as String] as? URL))
        }
    }

    func disappeared(_ handle: Handle) -> Disk.Change { .disappeared(identity(handle)) }

    private func identity(_ handle: Handle) -> Disk.ID? { Disk.ID(node: node(handle), mountedAt: description(handle)?[kDADiskDescriptionVolumePathKey as String] as? URL) }

    // --- [SESSIONS]

    func session() throws(DiskError) -> sending Native { try DiskError.require(create(), or: .unavailable) }

    private func handle(of id: Disk.ID, in native: Native) throws(DiskError) -> Handle {
        switch (lookup(native, id), id) {
        case (let handle?, _): handle
        case (nil, .device): throw .unreadable(id)
        case (nil, .volume): throw .absent(id)
        }
    }

    func disk(_ handle: Handle, of id: Disk.ID) throws(DiskError) -> Disk { try DiskError.require(disk(handle), or: .unreadable(id)) }

    fileprivate func disk(at id: Disk.ID) throws(DiskError) -> Disk {
        let target = try id.target
        let current = try disk(handle(of: target, in: session()), of: target)
        return switch target {
        case .device where current.id != target: throw .absent(target)
        default: current
        }
    }

    func confirmed(_ disk: Disk, in native: Native) throws(DiskError) -> Handle {
        let handle = try handle(of: disk.id, in: native)
        try disk.confirm(self.disk(handle, of: disk.id))
        return handle
    }
}

private actor Session {
    private let queue: DispatchSerialQueue
    private var teardown: (() -> Void)?

    init(on queue: DispatchSerialQueue, teardown: sending @escaping () -> Void) {
        self.queue = queue
        self.teardown = teardown
    }

    isolated deinit { teardown?() }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    func close() { teardown.take()?() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CallbackRegistry.Registration {
    fileprivate func listen<Native, Handle>(
        through arbitration: Disk.Arbitration<Native, Handle>, install: @escaping @Sendable (Native, UnsafeMutableRawPointer?) throws(DiskError) -> Void
    ) async throws(DiskError) {
        let queue = DispatchSerialQueue(label: String(reflecting: Handler.self))
        defer { await retire() }
        do throws(DiskError) {
            try await withTaskExecutorPreference(queue, isolation: nil) { @Sendable () async throws(DiskError) in
                try DiskError.checkCancellation()
                let native = try arbitration.session()
                try unsafe install(native, self.context)
                try DiskError.checkCancellation()
                arbitration.schedule(native, queue)
                defer { arbitration.schedule(native, nil) }
                do { try await Task.waitForCancellation() } catch { return }
            }
        } catch .cancelled { return }
    }
}

extension Disk {
    private static let observers = CallbackRegistry<(isObserved: Bool, receive: @Sendable (Change) -> Void)>()
    private static let probes = CallbackRegistry<@Sendable (Disk?) -> Void>()
    private static let approvers = CallbackRegistry<@Sendable (Approval) -> Refusal?>()
    private static let completions = CallbackRegistry<(id: ID, outcome: Deferred<Void, DiskError>)>()

    private static func withDeadline<Value: Sendable>(
        _ deadline: ContinuousClock.Instant?, for id: ID?, _ operation: @escaping @Sendable () async throws(DiskError) -> Value
    ) async throws(DiskError) -> Value {
        try DiskError.checkCancellation()
        let value =
            switch deadline {
            case let deadline?: try await Task.withDeadline(at: deadline, clock: .continuous, or: DiskError.timedOut(id), operation)
            case nil: try await operation()
            }
        try DiskError.checkCancellation()
        return value
    }

    // --- [LOOKUP]

    public init(mountedAt path: URL) throws(DiskError) { try self.init(mountedAt: path, through: Self.system) }

    init<Native, Handle>(mountedAt path: URL, through arbitration: Arbitration<Native, Handle>) throws(DiskError) { self = try arbitration.disk(at: .volume(path)) }

    public init(id: ID) throws(DiskError) { self = try Self.system.disk(at: id) }

    public func refreshed() throws(DiskError) -> Disk {
        let current = try Disk(id: id)
        try confirm(current)
        return current
    }

    public func wholeDisk() throws(DiskError) -> Disk? { try wholeDisk(through: Self.system) }

    func wholeDisk<Native, Handle>(through arbitration: Arbitration<Native, Handle>) throws(DiskError) -> Disk? {
        let native = try arbitration.session()
        return try arbitration.whole(arbitration.confirmed(self, in: native)).map { handle throws(DiskError) -> Disk in
            let whole = try arbitration.disk(handle, of: id)
            try DiskError.require(whole.media.isWhole == true, .unreadable(id))
            let selection = whole.id == id ? self : nil
            try selection?.confirm(whole)
            return whole
        }
    }

    // --- [OBSERVATION]

    @concurrent public static func all(deadline: ContinuousClock.Instant? = nil) async throws(DiskError) -> [Disk] {
        try await all(through: system, mounted: MountedVolume.mountPoints, deadline: deadline)
    }

    static func all<Native, Handle>(
        through arbitration: Arbitration<Native, Handle>, mounted: @escaping @Sendable () -> [URL]?, deadline: ContinuousClock.Instant? = nil
    ) async throws(DiskError) -> [Disk] {
        try await withDeadline(deadline, for: nil) { () async throws(DiskError) in
            let (lists, session) = try observation(nil, through: arbitration, mounted: mounted)
            defer { await session.close() }
            let opening = await lists.first { _ in true }
            return try DiskError.require(opening, or: Task.isCancelled ? .cancelled : .unavailable)
        }
    }

    public static func connected(observing observe: (@Sendable (Change) -> Void)? = nil) throws(DiskError) -> AsyncStream<[Disk]> {
        try connected(observing: observe, through: system, mounted: MountedVolume.mountPoints)
    }

    static func connected<Native, Handle>(
        observing observe: (@Sendable (Change) -> Void)?, through arbitration: Arbitration<Native, Handle>, mounted: @escaping @Sendable () -> [URL]?
    ) throws(DiskError) -> AsyncStream<[Disk]> { try observation(observe, through: arbitration, mounted: mounted).lists }

    private static func observation<Native, Handle>(
        _ observe: (@Sendable (Change) -> Void)?, through arbitration: Arbitration<Native, Handle>, mounted: @escaping @Sendable () -> [URL]?
    ) throws(DiskError) -> (lists: AsyncStream<[Disk]>, session: Session) {
        let pending = Mutex((connections: Connections(), opening: [Disk]?.none, changed: false))
        let (wakes, wake) = AsyncStream<Void>.makeStream()
        let receive = { @Sendable (change: Change) in
            observe?(change)
            let volumes: Set<ID>?
            switch change {
            case .disappeared(nil):
                let ids = mounted().flatMap { urls -> Set<ID>? in
                    let ids = urls.compactMap { url in ID(node: nil, mountedAt: url) }
                    return ids.count == urls.count ? Set(ids) : nil
                }
                switch ids {
                case let mounted?: volumes = mounted
                case nil:
                    observe?(.enumerationFailed)
                    return
                }
            default: volumes = nil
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
                let native = try arbitration.session()
                unsafe arbitration.observe(native, registration.context)
                arbitration.schedule(native, queue)
                return Session(on: queue) {
                    arbitration.schedule(native, nil)
                    registration.cancel()
                }
            }
        }.get()
        wake.onTermination = { _ in
            registration.cancel()
            extendLifetime(session)
        }
        let turns = AsyncLock()
        let lists = AsyncStream<[Disk]>(
            unfolding: {
                try? await turns.withLock { () async -> [Disk]? in
                    await wakes.first { _ in true }.flatMap { _ in
                        pending.withLock { state -> [Disk]? in
                            switch state.opening.take() {
                            case let opening?: return Task.isCancelled ? nil : opening
                            case nil:
                                state.changed = false
                                return Task.isCancelled ? nil : state.connections.disks.elements
                            }
                        }
                    }
                }
            }, onCancel: { wake.finish() })
        return (lists, session)
    }

    static func report(in context: UnsafeMutableRawPointer?, _ read: (Bool) -> Change) { _ = unsafe observers.withHandler(for: context) { observer in observer.receive(read(observer.isObserved)) } }

    // --- [ARBITRATION]

    public func mount(at folder: URL? = nil, wholeDisk: Bool = false, followingLinks: Bool = true, arguments: [String] = [], deadline: ContinuousClock.Instant? = nil) async throws(DiskError) {
        let destination = try folder.map { url throws(DiskError) in
            try DiskError.require(url.absoluteFilePath != nil, .invalidPath(url))
            return url
        }
        let options = DADiskMountOptions((wholeDisk ? kDADiskMountOptionWhole : kDADiskMountOptionDefault) | (followingLinks ? 0 : kDADiskMountOptionNoFollow))
        try await unsafe arbitrate(deadline: deadline) { disk, completed, context in
            unsafe arguments.withMountVector { vector in unsafe DADiskMountWithArguments(disk, destination as CFURL?, options, completed, context, vector) }
        }
    }

    public func rename(to name: String, deadline: ContinuousClock.Instant? = nil) async throws(DiskError) {
        try await unsafe arbitrate(deadline: deadline) { disk, completed, context in unsafe DADiskRename(disk, name as CFString, DADiskRenameOptions(kDADiskRenameOptionDefault), completed, context) }
    }

    public func unmount(wholeDisk: Bool = false, force: Bool = false, deadline: ContinuousClock.Instant? = nil) async throws(DiskError) {
        let options = DADiskUnmountOptions((wholeDisk ? kDADiskUnmountOptionWhole : kDADiskUnmountOptionDefault) | (force ? kDADiskUnmountOptionForce : 0))
        try await unsafe arbitrate(deadline: deadline) { disk, completed, context in unsafe DADiskUnmount(disk, options, completed, context) }
    }

    public func eject(deadline: ContinuousClock.Instant? = nil) async throws(DiskError) {
        try await unsafe arbitrate(deadline: deadline) { disk, completed, context in unsafe DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), completed, context) }
    }

    private func arbitrate(deadline: ContinuousClock.Instant?, _ submit: @escaping @Sendable (DADisk, DADiskMountCallback, UnsafeMutableRawPointer?) -> Void) async throws(DiskError) {
        try await unsafe arbitrate(through: Self.system, deadline: deadline) { disk, context in
            unsafe submit(disk, { _, dissenter, context in unsafe Disk.complete(in: context) { dissenter.map(Refusal.init) } }, context)
        }
    }

    func arbitrate<Native, Handle>(
        through arbitration: Arbitration<Native, Handle>, deadline: ContinuousClock.Instant? = nil, _ submit: @escaping @Sendable (Handle, UnsafeMutableRawPointer?) -> Void
    ) async throws(DiskError) { try await unsafe request(through: arbitration, deadline: deadline, submit: submit, release: nil) {} }

    @concurrent func request<Native, Handle, Value: Sendable>(
        through arbitration: Arbitration<Native, Handle>, deadline: ContinuousClock.Instant?, submit: @escaping @Sendable (Handle, UnsafeMutableRawPointer?) -> Void,
        release: (@Sendable (Handle) -> Void)?, _ operation: @Sendable () async throws(DiskError) -> Value
    ) async throws(DiskError) -> Value {
        let opened = Mutex<Session?>(nil)
        let outcome = Deferred<Void, DiskError>()
        let registration = Self.completions.register((id: id, outcome: outcome))
        let queue = DispatchSerialQueue(label: String(reflecting: Refusal.self))
        defer {
            await opened.withLock { $0.take() }?.close()
            await registration.retire()
        }
        try await Self.withDeadline(deadline, for: id) { () async throws(DiskError) in
            try await withTaskCancellationHandler { () async throws(DiskError) in
                let session = try await withTaskExecutorPreference(queue, isolation: nil) { @Sendable () async throws(DiskError) -> Session in
                    try DiskError.checkCancellation()
                    let native = try arbitration.session()
                    let handle = try arbitration.confirmed(self, in: native)
                    try DiskError.require(deadline.map { .now < $0 } ?? true, .timedOut(self.id))
                    try DiskError.checkCancellation()
                    unsafe submit(handle, registration.context)
                    let schedule: (@Sendable (Native, DispatchQueue?) -> Void)? =
                        switch (outcome.result, release) {
                        case (.failure?, _), (.success?, nil): nil
                        default: arbitration.schedule
                        }
                    schedule?(native, queue)
                    return Session(on: queue) {
                        let unclaim = outcome.result?.success == nil ? nil : release
                        unclaim?(handle)
                        schedule?(native, nil)
                    }
                }
                opened.withLock { $0 = session }
                try await outcome.wait().get()
            } onCancel: {
                outcome.resolve(with: .failure(.cancelled))
            }
        }
        return try await operation()
    }

    static func complete(in context: UnsafeMutableRawPointer?, _ read: () -> Refusal?) {
        _ = unsafe completions.withHandler(for: context) { request in request.outcome.resolve(with: read().map { .failure(.refused(request.id, $0)) } ?? .success(())) }
    }

    // --- [CLAIMS]

    public func isClaimed() throws(DiskError) -> Bool { try DADiskIsClaimed(Self.system.confirmed(self, in: Self.system.session())) }

    public func withClaim<Value: Sendable>(deadline: ContinuousClock.Instant? = nil, _ operation: @Sendable () async throws(DiskError) -> Value) async throws(DiskError) -> Value {
        try await unsafe request(
            through: Self.system, deadline: deadline,
            submit: { disk, context in
                unsafe DADiskClaim(
                    disk, DADiskClaimOptions(kDADiskClaimOptionDefault), { _, context in unsafe Disk.completions.withHandler(for: context) { _ in unsafe Refusal(.busy).retainedDissenter } }, context,
                    { _, dissenter, context in unsafe Disk.complete(in: context) { dissenter.map(Refusal.init) } }, context)
            }, release: { DADiskUnclaim($0) }, operation)
    }

    // --- [APPROVAL]

    @concurrent public static func approve(
        operations: Set<Approval.Operation> = Set(Approval.Operation.allCases), matching match: Match? = nil, _ decide: @escaping @Sendable (Approval) -> Refusal? = \.refusalWhileHeld
    ) async throws(DiskError) { try await approve(operations.isEmpty ? nil : decide, through: system(approving: operations, matching: match)) }

    @concurrent static func approve<Native, Handle>(_ decide: (@Sendable (Approval) -> Refusal?)?, through arbitration: Arbitration<Native, Handle>) async throws(DiskError) {
        let registration = decide.map(approvers.register)
        try await unsafe registration?.listen(through: arbitration, install: arbitration.approve)
    }

    @concurrent public static func peek(matching match: Match? = nil, order: Int32 = 0, _ inspect: @escaping @Sendable (Disk?) -> Void) async throws(DiskError) {
        try await unsafe probes.register(inspect).listen(through: system) { session, context throws(DiskError) in
            try unsafe DARegisterDiskPeekCallback(
                session, match?.criteria, Int(order), { disk, context in _ = unsafe Disk.probes.withHandler(for: context) { receive in receive(Disk.system.disk(disk)) } }, context)
        }
    }

    static func answer(in context: UnsafeMutableRawPointer?, missing: Refusal? = Refusal(.error), _ read: () -> Approval?) -> Refusal? {
        let decision = unsafe approvers.withHandler(for: context) { decide -> Refusal? in
            switch read() {
            case let approval?: decide(approval)
            case nil: Refusal(.error)
            }
        }
        return decision ?? missing
    }

    // --- [SYSTEM]

    static let system: Arbitration<DASession, DADisk> = system(approving: Set(Approval.Operation.allCases), matching: nil)

    private static func system(approving operations: Set<Approval.Operation>, matching match: Match?) -> Arbitration<DASession, DADisk> {
        unsafe Arbitration(
            create: { DASessionCreate(nil) }, schedule: { session, queue in DASessionSetDispatchQueue(session, queue) },
            observe: { session, context in
                unsafe DARegisterDiskListCompleteCallback(session, { context in unsafe Disk.report(in: context) { _ in .listed } }, context)
                unsafe DARegisterDiskDescriptionChangedCallback(
                    session, nil, nil, { disk, keys, context in unsafe Disk.report(in: context) { isObserved in Disk.system.changed(disk, keys: keys as? [String], isObserved: isObserved) } }, context)
                unsafe DARegisterDiskDisappearedCallback(session, nil, { disk, context in unsafe Disk.report(in: context) { _ in Disk.system.disappeared(disk) } }, context)
                unsafe DARegisterDiskAppearedCallback(session, nil, { disk, context in unsafe Disk.report(in: context) { _ in Disk.system.appeared(disk) } }, context)
            },
            approve: { session, context throws(DiskError) in
                let criteria = try match?.criteria
                let mount = unsafe operations.contains(.mount) ? DARegisterDiskMountApprovalCallback : nil
                let unmount = unsafe operations.contains(.unmount) ? DARegisterDiskUnmountApprovalCallback : nil
                let eject = unsafe operations.contains(.eject) ? DARegisterDiskEjectApprovalCallback : nil
                unsafe mount?(session, criteria, { disk, context in unsafe Disk.dissenter(to: disk, Approval.mount, in: context) }, context)
                unsafe unmount?(session, criteria, { disk, context in unsafe Disk.dissenter(to: disk, Approval.unmount, in: context) }, context)
                unsafe eject?(session, criteria, { disk, context in unsafe Disk.dissenter(to: disk, Approval.eject, in: context) }, context)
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
        unsafe answer(in: context, missing: nil) { system.disk(disk).map(approval) }?.retainedDissenter
    }
}

extension Disk.Refusal { fileprivate var retainedDissenter: Unmanaged<DADissenter> { unsafe Unmanaged.passRetained(DADissenterCreate(nil, status.code, explanation as CFString?)) } }

extension [String] {
    func withMountVector(_ submit: (UnsafeMutablePointer<Unmanaged<CFString>?>?) -> Void) {
        let words = map { $0 as CFString }
        defer { extendLifetime(words) }
        withUnsafeTemporaryAllocation(of: Unmanaged<CFString>?.self, capacity: words.count + 1) { vector in
            let pointers = unsafe words.lazy.map { word -> Unmanaged<CFString>? in unsafe Unmanaged.passUnretained(word) }
            let end = unsafe vector.initialize(from: pointers).index
            unsafe vector.initializeElement(at: end, to: nil)
            unsafe submit(isEmpty ? nil : vector.baseAddress)
        }
    }
}
