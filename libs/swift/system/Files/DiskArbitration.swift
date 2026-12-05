package import CasePaths
import Darwin
@unsafe @preconcurrency package import DiskArbitration
import Dispatch
package import Foundation
import IOKit
import IOKit.storage
import SPI.DiskArbitration

// --- [MODELS] --------------------------------------------------------------------------

extension DADisk {
    @CasePathable
    package enum Event: Sendable {
        case appeared(DADisk)
        case descriptionChanged(DADisk, changed: [any PartialKeyPath<Description> & Sendable])
        case disappeared(DADisk)
        case listComplete
    }

    @CasePathable
    package enum Approval: Sendable {
        case mount(DADisk)
        case unmount(DADisk)
        case eject(DADisk)
    }

    package struct Description: Sendable {
        package private(set) var volumeKind: String?
        package private(set) var volumeMountable: Bool?
        package private(set) var volumeName: String?
        package private(set) var volumeNetwork: Bool?
        package private(set) var volumePath: URL?
        package private(set) var volumeType: String?
        package private(set) var volumeUUID: UUID?
        package private(set) var mediaBlockSize: Int?
        package private(set) var mediaBSDMajor: Int?
        package private(set) var mediaBSDMinor: Int?
        package private(set) var mediaBSDName: String?
        package private(set) var mediaBSDUnit: Int?
        package private(set) var mediaContent: String?
        package private(set) var mediaEjectable: Bool?
        package private(set) var mediaIcon: [String: String]?
        package private(set) var mediaKind: String?
        package private(set) var mediaLeaf: Bool?
        package private(set) var mediaName: String?
        package private(set) var mediaPath: String?
        package private(set) var mediaRemovable: Bool?
        package private(set) var mediaSize: Int?
        package private(set) var mediaType: String?
        package private(set) var mediaUUID: UUID?
        package private(set) var mediaWhole: Bool?
        package private(set) var mediaWritable: Bool?
        package private(set) var mediaEncrypted: Bool?
        package private(set) var mediaEncryptionDetail: Int?
        package private(set) var deviceGUID: Data?
        package private(set) var deviceInternal: Bool?
        package private(set) var deviceModel: String?
        package private(set) var devicePath: String?
        package private(set) var deviceProtocol: String?
        package private(set) var deviceRevision: String?
        package private(set) var deviceUnit: Int?
        package private(set) var deviceVendor: String?
        package private(set) var deviceTDMLocked: Bool?
        package private(set) var busName: String?
        package private(set) var busPath: String?
        package private(set) var repairRunning: Bool?
        package private(set) var appearanceTime: Date?
    }
}

extension DADisk.Description {
    private typealias Field = (key: String, path: any PartialKeyPath<Self> & Sendable, decode: @Sendable (inout Self, Any?) -> Void)

    private static let uuid: @Sendable (Any) -> UUID? = { (value: Any) -> UUID? in
        unsafe CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() ? UUID(unsafeDowncast(value as CFTypeRef, to: CFUUID.self)) : nil
    }

    private static let fields: [Field] = [
        field(kDADiskDescriptionVolumeKindKey, \.volumeKind),
        field(kDADiskDescriptionVolumeMountableKey, \.volumeMountable),
        field(kDADiskDescriptionVolumeNameKey, \.volumeName),
        field(kDADiskDescriptionVolumeNetworkKey, \.volumeNetwork),
        field(kDADiskDescriptionVolumePathKey, \.volumePath),
        field(kDADiskDescriptionVolumeTypeKey, \.volumeType),
        field(kDADiskDescriptionVolumeUUIDKey, \.volumeUUID, decode: uuid),
        field(kDADiskDescriptionMediaBlockSizeKey, \.mediaBlockSize),
        field(kDADiskDescriptionMediaBSDMajorKey, \.mediaBSDMajor),
        field(kDADiskDescriptionMediaBSDMinorKey, \.mediaBSDMinor),
        field(kDADiskDescriptionMediaBSDNameKey, \.mediaBSDName),
        field(kDADiskDescriptionMediaBSDUnitKey, \.mediaBSDUnit),
        field(kDADiskDescriptionMediaContentKey, \.mediaContent),
        field(kDADiskDescriptionMediaEjectableKey, \.mediaEjectable),
        field(kDADiskDescriptionMediaIconKey, \.mediaIcon),
        field(kDADiskDescriptionMediaKindKey, \.mediaKind),
        field(kDADiskDescriptionMediaLeafKey, \.mediaLeaf),
        field(kDADiskDescriptionMediaNameKey, \.mediaName),
        field(kDADiskDescriptionMediaPathKey, \.mediaPath),
        field(kDADiskDescriptionMediaRemovableKey, \.mediaRemovable),
        field(kDADiskDescriptionMediaSizeKey, \.mediaSize),
        field(kDADiskDescriptionMediaTypeKey, \.mediaType),
        field(kDADiskDescriptionMediaUUIDKey, \.mediaUUID, decode: uuid),
        field(kDADiskDescriptionMediaWholeKey, \.mediaWhole),
        field(kDADiskDescriptionMediaWritableKey, \.mediaWritable),
        field(kDADiskDescriptionMediaEncryptedKey, \.mediaEncrypted),
        field(kDADiskDescriptionMediaEncryptionDetailKey, \.mediaEncryptionDetail),
        field(kDADiskDescriptionDeviceGUIDKey, \.deviceGUID),
        field(kDADiskDescriptionDeviceInternalKey, \.deviceInternal),
        field(kDADiskDescriptionDeviceModelKey, \.deviceModel),
        field(kDADiskDescriptionDevicePathKey, \.devicePath),
        field(kDADiskDescriptionDeviceProtocolKey, \.deviceProtocol),
        field(kDADiskDescriptionDeviceRevisionKey, \.deviceRevision),
        field(kDADiskDescriptionDeviceUnitKey, \.deviceUnit),
        field(kDADiskDescriptionDeviceVendorKey, \.deviceVendor),
        field(kDADiskDescriptionDeviceTDMLockedKey, \.deviceTDMLocked),
        field(kDADiskDescriptionBusNameKey, \.busName),
        field(kDADiskDescriptionBusPathKey, \.busPath),
        field(kDADiskDescriptionRepairRunningKey, \.repairRunning),
        field(kDADiskDescriptionAppearanceTimeKey, \.appearanceTime) { (value: Any) -> Date? in (value as? Double).map { (seconds: Double) -> Date in Date(timeIntervalSinceReferenceDate: seconds) } },
    ]

    private static let pathByKey: [String: any PartialKeyPath<Self> & Sendable] = Dictionary(uniqueKeysWithValues: fields.map { field in (field.key, field.path) })

    package init?(_ disk: DADisk) {
        guard let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        self = Self.fields.reduce(into: Self()) { record, field in field.decode(&record, description[field.key]) }
    }

    static func keys(of paths: [any PartialKeyPath<Self> & Sendable]) -> CFArray {
        paths.compactMap { path in fields.first { field in field.path == path }?.key } as CFArray
    }

    static func paths(of keys: CFArray) -> [any PartialKeyPath<Self> & Sendable] {
        (keys as? [String] ?? []).compactMap { key in pathByKey[key] }
    }

    private static func field<Value>(
        _ key: CFString,
        _ path: any WritableKeyPath<Self, Value?> & Sendable,
        decode: @escaping @Sendable (Any) -> Value? = { (value: Any) -> Value? in value as? Value },
    ) -> Field {
        (key as String, path, { (record: inout Self, value: Any?) -> Void in record[keyPath: path] = value.flatMap(decode) })
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe private actor Registration<Element: Sendable> {
    // --- [STATE]

    private let session: DASession
    private let continuation: AsyncStream<Element>.Continuation
    private let decide: @Sendable (Element) -> DADissenter?
    private let queue = DispatchSerialQueue(label: String(reflecting: Element.self))

    private init(_ session: DASession, _ continuation: AsyncStream<Element>.Continuation, deciding decide: @escaping @Sendable (Element) -> DADissenter?) {
        self.session = session
        self.continuation = continuation
        self.decide = decide
        continuation.onTermination = { [self] _ in
            enqueue { registration in DASessionSetDispatchQueue(registration.session, nil) }
        }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated var context: UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(self).toOpaque() }

    // --- [LIFECYCLE]

    static func open(
        deciding decide: @escaping @Sendable (Element) -> DADissenter? = { _ in nil },
        register: (DASession, UnsafeMutableRawPointer) throws(FileFailure) -> Void,
    ) throws(FileFailure) -> AsyncStream<Element> {
        guard let session = DASessionCreate(nil) else { throw FileFailure(file: URL(filePath: _PATH_DEV, directoryHint: .isDirectory), reason: .arbitrationUnavailable) }
        let (elements, continuation) = AsyncStream<Element>.makeStream()
        let registration = Registration(session, continuation, deciding: decide)
        try unsafe register(session, registration.context)
        DASessionSetDispatchQueue(session, registration.queue)
        return elements
    }

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Registration) -> Void) {
        queue.async { [self] in assumeIsolated(work) }
    }

    // --- [DELIVERY]

    @discardableResult
    static func yield(_ element: Element, to context: UnsafeMutableRawPointer?) -> Unmanaged<DADissenter>? {
        let registration: Registration = unsafe Unmanaged<Registration>.fromOpaque(context.unsafelyUnwrapped).takeUnretainedValue()
        registration.continuation.yield(element)
        return unsafe registration.decide(element).map { (dissenter: DADissenter) -> Unmanaged<DADissenter> in unsafe Unmanaged.passRetained(dissenter) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DADisk {
    package static func events(matching match: CFDictionary? = nil, watching fields: [any PartialKeyPath<Description> & Sendable]? = nil) throws(FileFailure) -> AsyncStream<Event> {
        let watchedKeys = fields.map(Description.keys(of:))
        return try unsafe Registration<Event>.open { session, context in
            unsafe DARegisterDiskListCompleteCallback(session, { context in unsafe Registration<Event>.yield(.listComplete, to: context) }, context)
            unsafe DARegisterDiskAppearedCallback(session, match, { disk, context in unsafe Registration<Event>.yield(.appeared(disk), to: context) }, context)
            unsafe DARegisterDiskDescriptionChangedCallback(
                session,
                match,
                watchedKeys,
                { disk, keys, context in unsafe Registration<Event>.yield(.descriptionChanged(disk, changed: Description.paths(of: keys)), to: context) },
                context,
            )
            unsafe DARegisterDiskDisappearedCallback(session, match, { disk, context in unsafe Registration<Event>.yield(.disappeared(disk), to: context) }, context)
        }
    }

    package static func approvals(
        matching match: CFDictionary? = nil,
        deciding decide: @escaping @Sendable (Approval) -> DADissenter? = \.heldFilesDissenter,
    ) throws(FileFailure) -> AsyncStream<Approval> {
        try unsafe Registration<Approval>.open(deciding: decide) { session, context in
            unsafe DARegisterDiskMountApprovalCallback(session, match, { disk, context in unsafe Registration<Approval>.yield(.mount(disk), to: context) }, context)
            unsafe DARegisterDiskUnmountApprovalCallback(session, match, { disk, context in unsafe Registration<Approval>.yield(.unmount(disk), to: context) }, context)
            unsafe DARegisterDiskEjectApprovalCallback(session, match, { disk, context in unsafe Registration<Approval>.yield(.eject(disk), to: context) }, context)
        }
    }

    package func mount(at path: URL? = nil, options: DADiskMountOptions = DADiskMountOptions(kDADiskMountOptionDefault), arguments: [String] = []) async throws(FileFailure) {
        let strings: [CFString] = arguments.map { (argument: String) -> CFString in argument as CFString }
        try await unsafe arbitrate { disk, callback, context in
            var list: [Unmanaged<CFString>?] = unsafe strings.map { (string: CFString) -> Unmanaged<CFString>? in unsafe Unmanaged.passUnretained(string) } + [nil]
            list.withUnsafeMutableBufferPointer { (list: inout UnsafeMutableBufferPointer<Unmanaged<CFString>?>) -> Void in
                unsafe DADiskMountWithArguments(disk, path as CFURL?, options, callback, context, list.baseAddress)
            }
        }
    }

    package func rename(to name: String) async throws(FileFailure) {
        try await unsafe arbitrate { disk, callback, context in unsafe DADiskRename(disk, name as CFString, DADiskRenameOptions(kDADiskRenameOptionDefault), callback, context) }
    }

    package func unmount(options: DADiskUnmountOptions = DADiskUnmountOptions(kDADiskUnmountOptionDefault)) async throws(FileFailure) {
        try await unsafe arbitrate { disk, callback, context in unsafe DADiskUnmount(disk, options, callback, context) }
    }

    package func eject(options: DADiskEjectOptions = DADiskEjectOptions(kDADiskEjectOptionDefault)) async throws(FileFailure) {
        try await unsafe arbitrate { disk, callback, context in unsafe DADiskEject(disk, options, callback, context) }
    }

    private var node: URL {
        let devices = URL(filePath: _PATH_DEV, directoryHint: .isDirectory)
        return unsafe DADiskGetBSDName(self).map { (name: UnsafePointer<CChar>) -> URL in unsafe devices.appending(path: String(cString: name)) } ?? Description(self)?.volumePath ?? devices
    }

    private func arbitrate(_ request: (DADisk, DADiskMountCallback, UnsafeMutableRawPointer) -> Void) async throws(FileFailure) {
        let outcomes = try unsafe Registration<Result<Void, FileFailure>>.open { session, context throws(FileFailure) in
            let named: DADisk? = unsafe DADiskGetBSDName(self).flatMap { (name: UnsafePointer<CChar>) -> DADisk? in unsafe DADiskCreateFromBSDName(nil, session, name) }
            guard let disk = named ?? Description(self)?.volumePath.flatMap({ (volume: URL) -> DADisk? in DADiskCreateFromVolumePath(nil, session, volume as CFURL) }) else {
                throw FileFailure(file: node, reason: .arbitrationUnavailable)
            }
            unsafe request(
                disk,
                { disk, dissenter, context in
                    let outcome: Result<Void, FileFailure> =
                        dissenter.map { (dissenter: DADissenter) -> Result<Void, FileFailure> in .failure(FileFailure(file: disk.node, reason: dissenter.reason)) } ?? .success(())
                    unsafe Registration<Result<Void, FileFailure>>.yield(outcome, to: context)
                },
                context,
            )
        }
        guard let outcome = await outcomes.first(where: { (_: Result<Void, FileFailure>) -> Bool in true }) else { throw FileFailure(file: node, reason: .cancelled) }
        try outcome.get()
    }
}

extension DADisk.Approval {
    package var heldFilesDissenter: DADissenter? {
        switch self {
            case .mount:
                return nil
            case .unmount(let disk):
                let volume: [URL] = DADisk.Description(disk)?.volumePath.map { (volume: URL) -> [URL] in [volume] } ?? []
                return Self.dissent(holding: volume, options: PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
            case .eject(let disk):
                let media: io_service_t = DADiskCopyIOMedia(disk)
                guard media != IO_OBJECT_NULL else { return nil }
                var iterator: io_iterator_t = IO_OBJECT_NULL
                let walked: kern_return_t = unsafe IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
                guard walked == KERN_SUCCESS else {
                    _ = IOObjectRelease(media)
                    return DADissenterCreate(nil, walked, nil)
                }
                defer { _ = IOObjectRelease(iterator) }
                let names: [String] = sequence(first: media) { _ in
                    let next: io_service_t = IOIteratorNext(iterator)
                    return next == IO_OBJECT_NULL ? nil : next
                }
                .compactMap { service in
                    defer { _ = IOObjectRelease(service) }
                    return unsafe IOObjectConformsTo(service, kIOMediaClass) != 0
                        ? unsafe IORegistryEntryCreateCFProperty(service, kIOBSDNameKey as CFString, nil, 0)?.takeRetainedValue() as? String
                        : nil
                }
                let devices = URL(filePath: _PATH_DEV, directoryHint: .isDirectory)
                let nodes: [URL] = names.flatMap { name in [devices.appending(path: name), devices.appending(path: "r" + name)] }
                return Self.dissent(holding: nodes, options: PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        }
    }

    private static func dissent(holding files: [URL], options: Int32) -> DADissenter? {
        let group = UInt32(bitPattern: getpgrp())
        let selfPID = getpid()
        let stride = MemoryLayout<pid_t>.stride
        let held: Bool = files.contains { (file: URL) -> Bool in
            let path: String = file.path(percentEncoded: false)
            let size: Int32 = unsafe proc_listpidspath(UInt32(PROC_PGRP_ONLY), group, path, UInt32(options), nil, 0)
            guard size > 0 else { return false }
            var capacity = Int(size) / stride
            for _ in 0..<4 {
                capacity = min(capacity + max(capacity / 4, 16), Int(Int32.max) / stride)
                let holders: [pid_t] = unsafe [pid_t](unsafeUninitializedCapacity: capacity) { buffer, count in
                    let filled: Int32 = unsafe proc_listpidspath(UInt32(PROC_PGRP_ONLY), group, path, UInt32(options), buffer.baseAddress, Int32(buffer.count * stride))
                    count = Int(max(filled, 0)) / stride
                }
                if holders.contains(selfPID) { return true }
                if holders.count < capacity { return false }
                capacity *= 2
            }
            return false
        }
        return held ? DADissenterCreate(nil, DAReturn(truncatingIfNeeded: kDAReturnBusy), nil) : nil
    }
}

extension UUID {
    init(_ identifier: CFUUID) {
        self = unsafe UUID(uuid: unsafeBitCast(CFUUIDGetUUIDBytes(identifier), to: uuid_t.self))
    }
}

extension DADissenter {
    fileprivate var reason: FileFailure.Reason {
        let status: DAReturn = DADissenterGetStatus(self)
        let process: pid_t = DADissenterGetProcessID(self)
        let explanation: [String: Any]? = DADissenterGetStatusString(self).map { (explanation: CFString) -> [String: Any] in [NSLocalizedFailureReasonErrorKey: explanation as String] }
        return .rejected(NSError(domain: NSMachErrorDomain, code: Int(status), userInfo: explanation), process: process == 0 ? nil : process)
    }
}
