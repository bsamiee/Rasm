import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

let pacedFlag = "--paced"

// --- [OPERATIONS] ----------------------------------------------------------------------

func nextLine() -> String? {
    errno = 0
    let line = readLine()
    guard line == nil, errno == EINTR else { return line }
    clearerr(stdin)
    return nextLine()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    let paced = CommandLine.arguments.contains(pacedFlag)
    if paced {
        print(ProcessInfo.processInfo.processIdentifier)
        fflush(stdout)
    }
    for value in 0... {
        guard !paced || nextLine() != nil else { break }
        let following = value + names.count
        print(following)
        fflush(stdout)
    }
}

run()
