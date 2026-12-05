@unsafe @preconcurrency package import CoreFoundation

// --- [SERVICES] ------------------------------------------------------------------------

@safe package struct RunLoopSource: ~Copyable {
    // --- [STATE]

    private let source: CFRunLoopSource
    private let port: CFMachPort?
    private let runLoop: CFRunLoop
    private let mode: CFRunLoopMode

    package init?(port: CFMachPort, order: CFIndex = 0, runLoop: CFRunLoop = CFRunLoopGetMain(), mode: CFRunLoopMode = .commonModes) {
        guard let source = CFMachPortCreateRunLoopSource(nil, port, order) else { return nil }
        self.source = source
        self.port = port
        self.runLoop = runLoop
        self.mode = mode
        CFRunLoopAddSource(runLoop, source, mode)
    }

    package init(source: CFRunLoopSource, runLoop: CFRunLoop = CFRunLoopGetMain(), mode: CFRunLoopMode = .commonModes) {
        self.source = source
        self.port = nil
        self.runLoop = runLoop
        self.mode = mode
        CFRunLoopAddSource(runLoop, source, mode)
    }

    deinit {
        CFRunLoopRemoveSource(runLoop, source, mode)
        CFRunLoopSourceInvalidate(source)
        if let port { CFMachPortInvalidate(port) }
    }
}
