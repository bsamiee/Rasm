import XCTest

// --- [OPERATIONS] ----------------------------------------------------------------------

extension XCTestCase {
    func benchmark(_ invocation: XCTMeasureOptions.InvocationOptions, _ block: () -> Void) {
        let options = XCTMeasureOptions.default
        options.iterationCount = 10
        options.invocationOptions = invocation
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()], options: options, block: block)
    }
}
