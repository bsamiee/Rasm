import Darwin
package import Dispatch
import Files
import Foundation
import Processes
import Synchronization
package import System
package import XPC
import launch

// --- [SERVICES] ------------------------------------------------------------------------

package enum LaunchdCheckIn {
    private static let handled = Mutex<Set<String>>([])

    package static func current() throws(LaunchdFailure) -> LaunchdService {
        let process: pid_t = getpid()
        let executable: FilePath
        do throws(Errno) {
            let raw = try ProcessInstance(of: process).executable()
            executable = try URL(filePath: raw.string).canonical().filePath
        } catch {
            throw LaunchdFailure(subject: String(process), reason: .system(error))
        }
        for folder in sequence(state: executable, next: { folder in folder.removeLastComponent() ? folder : nil }) {
            let candidates = try LaunchdService.declared(in: URL(filePath: folder.string, directoryHint: .isDirectory))
            let matching = try candidates.filter { service throws(LaunchdFailure) in try service.canonicalExecutable() == executable }
            switch (matching.first, matching.count) {
                case (_, 0): continue
                case (let service?, 1): return service
                default: throw LaunchdFailure(subject: executable.string, reason: .ambiguous(matching.map(\.label)))
            }
        }
        throw LaunchdFailure(subject: executable.string, reason: .undeclared)
    }

    package static func activateSocket(named name: String) throws(LaunchdFailure) -> [FileDescriptor] {
        var fds: UnsafeMutablePointer<Int32>?
        var count = 0
        let status: Int32 = withUnsafeMutablePointer(to: &fds) { slot in
            unsafe slot.withMemoryRebound(to: UnsafeMutablePointer<Int32>.self, capacity: 1) { pointer in
                unsafe launch_activate_socket(name, pointer, &count)
            }
        }
        switch status {
            case 0:
                defer { unsafe free(fds) }
                guard let fds = unsafe fds, count > 0 else { return [] }
                return unsafe UnsafeBufferPointer(start: fds, count: count).map(FileDescriptor.init(rawValue:))
            case ESRCH:
                return []
            default:
                throw LaunchdFailure(subject: name, reason: .system(Errno(rawValue: status)))
        }
    }

    package static func registerEventHandler(stream: String, queue: DispatchQueue? = nil, handler: @escaping @Sendable (XPCDictionary) -> Void) throws(LaunchdFailure) {
        try handled.withLock { streams throws(LaunchdFailure) in
            guard streams.insert(stream).inserted else { throw LaunchdFailure(subject: stream, reason: .alreadyHandled) }
            unsafe xpc_set_event_stream_handler(stream, queue) { event in handler(XPCDictionary(event)) }
        }
    }

    package static func checkIn(
        events handler: @escaping @Sendable (_ stream: String, _ event: XPCDictionary) -> Void
    ) throws(LaunchdFailure) -> [String: Result<[FileDescriptor], LaunchdFailure>] {
        let service = try current()
        try handled.withLock { streams throws(LaunchdFailure) in
            guard streams.isDisjoint(with: service.plist.launchEvents) else { throw LaunchdFailure(subject: service.label, reason: .alreadyHandled) }
            for stream in service.plist.launchEvents { unsafe xpc_set_event_stream_handler(stream, nil) { event in handler(stream, XPCDictionary(event)) } }
            streams.formUnion(service.plist.launchEvents)
        }
        return service.plist.socketNames.reduce(into: [:]) { activated, name in
            let sockets = Result { () throws(LaunchdFailure) in try activateSocket(named: name) }
            if case .success(let list) = sockets, list.isEmpty { return }
            activated[name] = sockets
        }
    }
}
