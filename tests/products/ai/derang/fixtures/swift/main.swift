import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

let pacedFlag = "--paced"

// --- [COMPOSITION] ---------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    let paced = CommandLine.arguments.contains(pacedFlag)
    if paced {
        print(ProcessInfo.processInfo.processIdentifier)
        fflush(stdout)
    }
    for value in 0... {
        guard !paced || readLine() != nil else { break }
        let following = value + names.count
        print(following)
        fflush(stdout)
    }
}

run()
