package import CasePaths
import Darwin
@unsafe @preconcurrency package import DiskArbitration
import Dispatch
import Foundation
import IOKit
import IOKit.storage

// --- [MODELS] --------------------------------------------------------------------------

extension DADisk {
    @CasePathable
    package enum Event: Sendable {
        case appeared(DADisk)
        case descriptionChanged(DADisk, keys: [String])
        case disappeared(DADisk)
    }

    @CasePathable
    package enum Approval: Sendable {
        case unmount(DADisk, dissenter: DADissenter?)
        case eject(DADisk, dissenter: DADissenter?)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe private actor Registration<Element: Sendable> {
    // --- [STATE]

    private let continuation: AsyncStream<Element>.Continuation
    private let queue = DispatchSerialQueue(label: String(reflecting: Element.self))
    private var schedule: Schedule?

    init(_ session: DASession, _ continuation: AsyncStream<Element>.Continuation) {
        self.continuation = continuation
        enqueue { (registration: isolated Registration) -> Void in registration.schedule = Schedule(session, on: registration.queue) }
        continuation.onTermination = { [self] (_: AsyncStream<Element>.Continuation.Termination) -> Void in
            enqueue { (registration: isolated Registration) -> Void in registration.schedule = nil }
        }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [LIFECYCLE]

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Registration) -> Void) {
        queue.async { [self] in assumeIsolated(work) }
    }

    struct Schedule: ~Copyable {
        let session: DASession

        init(_ session: DASession, on queue: DispatchSerialQueue) {
            DASessionSetDispatchQueue(session, queue)
            self.session = session
        }

        deinit {
            DASessionSetDispatchQueue(session, nil)
        }
    }

    // --- [DELIVERY]

    static func session() throws(FileFailure) -> DASession {
        guard let session = DASessionCreate(nil) else { throw FileFailure(file: URL(filePath: _PATH_DEV, directoryHint: .isDirectory), reason: .unwatched) }
        return session
    }

    static func yield(_ element: Element, to context: UnsafeMutableRawPointer?) {
        unsafe context.map { (context: UnsafeMutableRawPointer) -> Registration in unsafe Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue() }?.continuation.yield(element)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DADisk {
    package static func events(matching match: CFDictionary? = nil, watching keys: CFArray? = nil) throws(FileFailure) -> AsyncStream<Event> {
        let (events, continuation) = AsyncStream<Event>.makeStream()
        let session: DASession = try Registration<Event>.session()
        let registration = Registration(session, continuation)
        let context: UnsafeMutableRawPointer = unsafe Unmanaged.passUnretained(registration).toOpaque()
        unsafe DARegisterDiskAppearedCallback(session, match, { disk, context in unsafe Registration<Event>.yield(.appeared(disk), to: context) }, context)
        unsafe DARegisterDiskDescriptionChangedCallback(
            session,
            match,
            keys,
            { disk, keys, context in unsafe Registration<Event>.yield(.descriptionChanged(disk, keys: keys as? [String] ?? []), to: context) },
            context,
        )
        unsafe DARegisterDiskDisappearedCallback(session, match, { disk, context in unsafe Registration<Event>.yield(.disappeared(disk), to: context) }, context)
        return events
    }

    package static func approvals(matching match: CFDictionary? = nil) throws(FileFailure) -> AsyncStream<Approval> {
        let (approvals, continuation) = AsyncStream<Approval>.makeStream()
        let session: DASession = try Registration<Approval>.session()
        let registration = Registration(session, continuation)
        let context: UnsafeMutableRawPointer = unsafe Unmanaged.passUnretained(registration).toOpaque()
        unsafe DARegisterDiskUnmountApprovalCallback(
            session,
            match,
            { disk, context in
                let volume: URL? = (DADiskCopyDescription(disk) as? [String: Any])?[kDADiskDescriptionVolumePathKey as String] as? URL
                let paths: [String] = volume.map { (volume: URL) -> [String] in [volume.path(percentEncoded: false)] } ?? []
                let dissenter: DADissenter? = dissent(holding: paths, options: UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY))
                unsafe Registration<Approval>.yield(.unmount(disk, dissenter: dissenter), to: context)
                guard let dissenter else { return nil }
                return unsafe Unmanaged.passRetained(dissenter)
            },
            context,
        )
        unsafe DARegisterDiskEjectApprovalCallback(
            session,
            match,
            { disk, context in
                let media: io_service_t = DADiskCopyIOMedia(disk)
                var iterator: io_iterator_t = IO_OBJECT_NULL
                let walked: kern_return_t = unsafe IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
                let names: [String] = sequence(first: media) { (_: io_service_t) -> io_service_t? in
                    let next: io_service_t = walked == KERN_SUCCESS ? IOIteratorNext(iterator) : IO_OBJECT_NULL
                    return next == IO_OBJECT_NULL ? nil : next
                }
                .compactMap { (service: io_service_t) -> String? in
                    defer { _ = IOObjectRelease(service) }
                    guard unsafe IOObjectConformsTo(service, kIOMediaClass) != 0 else { return nil }
                    return unsafe IORegistryEntryCreateCFProperty(service, kIOBSDNameKey as CFString, nil, 0)?.takeRetainedValue() as? String
                }
                _ = IOObjectRelease(iterator)
                let nodes: [String] = names.flatMap { (name: String) -> [String] in [_PATH_DEV + name, _PATH_DEV + "r" + name] }
                let dissenter: DADissenter? = dissent(holding: nodes, options: UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY))
                unsafe Registration<Approval>.yield(.eject(disk, dissenter: dissenter), to: context)
                guard let dissenter else { return nil }
                return unsafe Unmanaged.passRetained(dissenter)
            },
            context,
        )
        return approvals
    }
}

private func dissent(holding paths: [String], options: UInt32) -> DADissenter? {
    let group = UInt32(bitPattern: getpgrp())
    let held: Bool = paths.contains { (path: String) -> Bool in
        let size: Int32 = unsafe proc_listpidspath(UInt32(PROC_PGRP_ONLY), group, path, options, nil, 0)
        let holders: [pid_t] = unsafe [pid_t](unsafeUninitializedCapacity: Int(max(size, 0)) / MemoryLayout<pid_t>.stride) { buffer, count in
            let filled: Int32 = unsafe proc_listpidspath(UInt32(PROC_PGRP_ONLY), group, path, options, buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
            count = Int(max(filled, 0)) / MemoryLayout<pid_t>.stride
        }
        return holders.contains(getpid())
    }
    return held ? DADissenterCreate(nil, DAReturn(truncatingIfNeeded: kDAReturnBusy), nil) : nil
}
