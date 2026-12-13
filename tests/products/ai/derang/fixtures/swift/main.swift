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
    let pacing = CommandLine.arguments.lazy.compactMap(Pacing.init(rawValue:)).first
    _ = pacing.map { _ in report(Int(ProcessInfo.processInfo.processIdentifier)) }
    (0...).lazy.prefix { _ in pacing == nil || nextLine() != nil }.forEach { value in report(value + names.count)  // @breakpoint
    }
}

run()
