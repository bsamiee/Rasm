internal import Darwin
internal import Encoding
internal import Files
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct Sysctl {
    let name: String

    init(_ name: String) { self.name = name }

    func value<Value: BitwiseCopyable>(as _: Value.Type = Value.self) throws(HostError) -> Value {
        try unsafe readKernel { buffer throws(HostError) in
            switch try unsafe read(into: buffer.baseAddress, capacity: buffer.count) {
            case buffer.count: ()
            case let size: throw .init(.size(.sysctl(name), expected: buffer.count, read: size))
            }
        }
    }

    func string() throws(HostError) -> String {
        var text = [UInt8](repeating: 0, count: try unsafe read(into: nil, capacity: 0))
        do throws(HostError) { _ = try unsafe read(into: &text, capacity: text.count) } catch where error.reason == .system(.sysctl(name), .noMemory) { return try string() }
        return String(decoding: text.prefix { unit in unit != 0 }, as: UTF8.self)
    }

    private func read(into buffer: UnsafeMutableRawPointer?, capacity: Int) throws(HostError) -> Int {
        var size = capacity
        _ = try HostError.catching(as: HostError.system(.sysctl(name))) { () throws(Errno) in try fileCall { unsafe sysctlbyname(name, buffer, &size, nil, 0) } }
        return size
    }
}
