import Darwin
import System

// --- [OPERATIONS] ----------------------------------------------------------------------

func sysctlValue<Value: BitwiseCopyable>(_ name: String, _ empty: Value) throws(HostFailure) -> Value {
    var value: Value = empty
    var size: Int = MemoryLayout<Value>.size
    guard unsafe sysctlbyname(name, &value, &size, nil, 0) == 0 else { throw HostFailure(subject: name, reason: .system(Errno(rawValue: errno))) }
    guard size == MemoryLayout<Value>.size else { throw HostFailure(subject: name, reason: .size(expected: MemoryLayout<Value>.size, read: size)) }
    return value
}

func sysctlValue<Value: BitwiseCopyable>(_ mib: [Int32], _ empty: Value) throws(HostFailure) -> Value {
    var key: [Int32] = mib
    var value: Value = empty
    var size: Int = MemoryLayout<Value>.size
    let subject: String = mib.map(\.description).joined(separator: ".")
    guard unsafe sysctl(&key, u_int(key.count), &value, &size, nil, 0) == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
    guard size == MemoryLayout<Value>.size else { throw HostFailure(subject: subject, reason: .size(expected: MemoryLayout<Value>.size, read: size)) }
    return value
}

extension String {
    init(sysctl name: String) throws(HostFailure) {
        var size: Int = 0
        guard unsafe sysctlbyname(name, nil, &size, nil, 0) == 0 else { throw HostFailure(subject: name, reason: .system(Errno(rawValue: errno))) }
        var text: [UInt8] = Array(repeating: 0, count: size)
        guard unsafe sysctlbyname(name, &text, &size, nil, 0) == 0 else { throw HostFailure(subject: name, reason: .system(Errno(rawValue: errno))) }
        self.init(decoding: text.prefix(size).prefix { (unit: UInt8) -> Bool in unit != 0 }, as: UTF8.self)
    }

    init(sysctl mib: [Int32]) throws(HostFailure) {
        var key: [Int32] = mib
        var size: Int = 0
        let subject: String = mib.map(\.description).joined(separator: ".")
        guard unsafe sysctl(&key, u_int(key.count), nil, &size, nil, 0) == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
        var text: [UInt8] = Array(repeating: 0, count: size)
        guard unsafe sysctl(&key, u_int(key.count), &text, &size, nil, 0) == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
        self.init(decoding: text.prefix(size).prefix { (unit: UInt8) -> Bool in unit != 0 }, as: UTF8.self)
    }
}
