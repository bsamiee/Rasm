import Foundation

// --- [ENTRY_POINTS] --------------------------------------------------------------------

func run() {
    let names = ["ada", "grace", "linus"]
    func report(_ value: Int) {
        print(value)
        fflush(stdout)
    }
    func step(_ value: Int) {
        let following = value + names.count  // @breakpoint
        report(following)
    }
    let pacing = CommandLine.arguments.contains("--paced") ? stdin : nil
    switch pacing {
    case nil: (0...).forEach(step)
    case let stream?:
        report(Int(ProcessInfo.processInfo.processIdentifier))
        let input = sequence(state: stream) { stream in
            clearerr(stream)
            errno = 0
            return (readLine(), errno)
        }
        var commands = input.lazy.filter { line, error in line != nil || error != EINTR }.makeIterator()
        (0...).lazy.prefix { _ in commands.next()?.0 != nil }.forEach(step)
    }
}

run()
