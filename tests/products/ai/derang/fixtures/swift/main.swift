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

// --- [COMPOSITION] ---------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    func report(_ value: Int) {
        print(value)
        fflush(stdout)
    }
    let paced = CommandLine.arguments.contains("--paced")
    if paced { report(Int(ProcessInfo.processInfo.processIdentifier)) }
    (0...).lazy.prefix { _ in !paced || nextLine() != nil }.forEach { value in
        let following = value + names.count  // @breakpoint
        report(following)
    }
}

run()
