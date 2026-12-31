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

    func count() throws(HostError) -> Int32 {
        let count = try value(as: Int32.self)
        return try HostError.require(count < 0 ? nil : count, or: .outOfRange(.sysctl(name), Double(count)))
    }

    func string(capacity: Int = 0, limit: Int = 1 << 20) throws(HostError) -> String {
        let exhausted = HostError.system(.sysctl(name), .noMemory)
        let required = try unsafe read(into: nil, capacity: 0)
        let room = min(max(required, capacity), limit)
        try HostError.require(required >= 0 && required <= room, exhausted)
        do throws(HostError) {
            return try required == 0
                ? ""
                : String(unsafeUninitializedCapacity: room) { buffer throws(HostError) in
                    let count = try unsafe read(into: buffer.baseAddress, capacity: room)
                    try HostError.require((0...room).contains(count), .size(.sysctl(name), expected: room, read: count))
                    return unsafe buffer.prefix(count).firstIndex(of: 0) ?? count
                }
        } catch where error == exhausted && room < limit { return try string(capacity: room + min(room, limit - room), limit: limit) }
    }

    private func read(into buffer: UnsafeMutableRawPointer?, capacity: Int) throws(HostError) -> Int {
        var size = capacity
        _ = try HostError.catching(
            fileCall(retryingInterrupts: true) {
                size = capacity
                return unsafe query(name, buffer, &size)
            }
        ) { code in .system(.sysctl(name), code) }
        return size
    }
}
