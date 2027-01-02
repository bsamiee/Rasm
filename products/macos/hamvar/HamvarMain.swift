internal import Foundation
internal import Hamvar
internal import Hosting

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum HamvarMain {
    @MainActor static func main() async throws(any Error) {
        switch CommandLine.arguments.dropFirst() {
        case ["--refresh-services"]:
            let registration = try await LaunchdService.daemon().service.register(.refresh)
            print(String(decoding: try JSONEncoder().encode(registration), as: UTF8.self))
        default: Hamvar.Application.main()
        }
    }
}
