import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum Pacing: String { case paced = "--paced" }

// --- [OPERATIONS] ----------------------------------------------------------------------

func nextLine() -> String? {
    errno = 0
    let line = readLine()
    switch (line, errno) {
    case (nil, EINTR):
        clearerr(stdin)
        return nextLine()
    default: return line
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    func report(_ value: Int) {
        print(value)
        fflush(stdout)
    }
    let counts = 0...
    let pacing = CommandLine.arguments.lazy.compactMap(Pacing.init(rawValue:)).first
    switch pacing {
    case .paced:
        report(Int(ProcessInfo.processInfo.processIdentifier))
        counts.lazy.prefix { _ in nextLine() != nil }.forEach { value in report(value + names.count) }
    case nil: counts.forEach { value in report(value + names.count) }
    }
}

run()
