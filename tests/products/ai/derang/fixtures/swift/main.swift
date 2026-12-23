import Foundation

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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    func report(_ value: Int) {
        print(value)
        fflush(stdout)
    }
    let mayAdvance: () -> Bool =
        CommandLine.arguments.first { $0 == "--paced" }.map { _ in
            report(Int(ProcessInfo.processInfo.processIdentifier))
            return { nextLine() != nil }
        } ?? { true }
    (0...).lazy.prefix { _ in mayAdvance() }.forEach { value in
        let following = value + names.count  // @breakpoint
        report(following)
    }
}

run()
