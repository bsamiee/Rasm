internal import CDarwin.Process
internal import Darwin
internal import Encoding
internal import Files
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

package func readKernel<Value: BitwiseCopyable, Failure: Error>(_ query: (UnsafeMutableRawBufferPointer) throws(Failure) -> Void) throws(Failure) -> Value {
    try withUnsafeTemporaryAllocation(byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment) { buffer throws(Failure) -> Value in
        _ = unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0)
        try unsafe query(buffer)
        return unsafe buffer.load(as: Value.self)
    }
}

func kernelName<Field: BitwiseCopyable>(_ field: borrowing Field) -> String? {
    withUnsafeBytes(of: field) { bytes in
        let name = unsafe bytes.prefix { $0 != 0 }
        return unsafe name.isEmpty ? nil : String(decoding: name, as: UTF8.self)
    }
}

func information<Info: BitwiseCopyable>(of process: pid_t, _ flavor: Int32, as _: Info.Type = Info.self, argument: UInt64 = 0) throws(Errno) -> Info {
    try Errno.require(process > 0, .noSuchProcess)
    return try unsafe readKernel { buffer throws(Errno) in
        let bytes = try processByteCount { unsafe proc_pidinfo(process, flavor, argument, buffer.baseAddress, Int32(buffer.count)) }
        try Errno.require(Int(bytes) == buffer.count, bytes == 0 ? .noSuchProcess : .ioError)
    }
}

func executablePath(_ query: (inout [CChar], UInt32) -> Int32) throws(Errno) -> FilePath {
    try FilePath(capacity: Int(processPathCapacity)) { path, capacity in
        errno = ENOENT
        let length = query(&path, UInt32(capacity))
        return length > 0 ? length : -1
    }
}

func fileDescriptors(of pid: pid_t) throws(Errno) -> [proc_fdinfo] {
    try Errno.require(pid > 0, .noSuchProcess)
    return try unsafe listKernel(of: proc_fdinfo.self) { buffer, size throws(Errno) in try processByteCount { unsafe proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, size) } }
}

func listKernel<Element>(of _: Element.Type, capacity: Int = 0, _ query: (UnsafeMutablePointer<Element>?, Int32) throws(Errno) -> Int32) throws(Errno) -> [Element] {
    let stride = MemoryLayout<Element>.stride
    let limit = Int(Int32.max) / stride
    try Errno.require((0...limit).contains(capacity), .overflow)
    let size = capacity * stride
    var written = 0
    let listed = try unsafe [Element](unsafeUninitializedCapacity: capacity) { buffer, count throws(Errno) in
        written = try unsafe Int(query(buffer.isEmpty ? nil : buffer.baseAddress, Int32(size)))
        try Errno.require(written >= 0 && (written >= size || written.isMultiple(of: stride)), .ioError)
        count = written < size ? written / stride : 0
    }
    switch written {
    case 0, ..<size: return listed
    default:
        try Errno.require(capacity < limit && written / stride < limit, .overflow)
        return try unsafe listKernel(of: Element.self, capacity: min(limit, max(written / stride + 1, capacity * 2)), query)
    }
}

func processByteCount(allowingEmpty: Bool = false, _ operation: () -> Int32) throws(Errno) -> Int32 {
    try fileCall(retryingInterrupts: true) {
        errno = 0
        let bytes = operation()
        return bytes == 0 && errno != 0 && !allowingEmpty ? -1 : bytes
    }
}

func controlBytes(_ name: [Int32], into buffer: UnsafeMutableRawPointer?, size: Int32) throws(Errno) -> Int32 {
    var (name, length) = (name, Int(size))
    _ = try fileCall(retryingInterrupts: true) {
        length = Int(size)
        return unsafe sysctl(&name, u_int(name.count), buffer, &length, nil, 0)
    }
    try Errno.require(length >= 0, .overflow)
    return try Errno.require(Int32(exactly: length), or: .overflow)
}

func checkPOSIX(_ status: Int32) throws(Errno) { try Errno.require(status == 0, Errno(rawValue: status)) }
