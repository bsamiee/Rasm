internal import Darwin
internal import Encoding
internal import Files
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@safe struct Sysctl {
    let name: String
    var query: (String, UnsafeMutableRawPointer?, inout Int) -> Int32 = { name, buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }

    init(_ name: String) { self.name = name }

    func value<Value: BitwiseCopyable>(as _: Value.Type = Value.self) throws(HostError) -> Value {
        try unsafe readKernel { buffer throws(HostError) in try HostQuery.sysctl(name).check(size: unsafe read(into: buffer.baseAddress, capacity: buffer.count), expected: buffer.count) }
    }

    func string(capacity: Int = 0, limit: Int = 1 << 20) throws(HostError) -> String {
        let room = max(try unsafe read(into: nil, capacity: 0), capacity)
        var text = [UInt8](repeating: 0, count: room)
        do throws(HostError) { _ = try unsafe read(into: &text, capacity: room) } catch where error == .system(.sysctl(name), .noMemory) && room < limit {
            return try string(capacity: max(1, room) * 2, limit: limit)
        }
        return String(decoding: text.prefix { unit in unit != 0 }, as: UTF8.self)
    }

    private func read(into buffer: UnsafeMutableRawPointer?, capacity: Int) throws(HostError) -> Int {
        var size = capacity
        _ = try HostError.catching(fileCall { unsafe query(name, buffer, &size) }) { code in .system(.sysctl(name), code) }
        return size
    }
}
