@unsafe @preconcurrency package import CoreFoundation

// --- [SERVICES] ------------------------------------------------------------------------

@safe package struct RunLoopSource: ~Copyable, Sendable {
    private let source: CFRunLoopSource
    private let port: CFMachPort?
    private let runLoop: CFRunLoop
    private let mode: CFRunLoopMode

    private init(_ source: CFRunLoopSource, port: CFMachPort?, runLoop: CFRunLoop, mode: CFRunLoopMode) {
        (self.source, self.port, self.runLoop, self.mode) = (source, port, runLoop, mode)
        CFRunLoopAddSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }

    package init?(port: CFMachPort, order: CFIndex = 0, runLoop: CFRunLoop = CFRunLoopGetMain(), mode: CFRunLoopMode = .commonModes) {
        guard let source = CFMachPortCreateRunLoopSource(nil, port, order) else { return nil }
        self.init(source, port: port, runLoop: runLoop, mode: mode)
    }

    package init(source: CFRunLoopSource, runLoop: CFRunLoop = CFRunLoopGetMain(), mode: CFRunLoopMode = .commonModes) {
        self.init(source, port: nil, runLoop: runLoop, mode: mode)
    }

    deinit {
        if let port { CFMachPortInvalidate(port) }
        CFRunLoopRemoveSource(runLoop, source, mode)
    }
}
