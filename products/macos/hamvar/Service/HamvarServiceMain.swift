internal import HamvarService

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum HamvarServiceMain { static func main() async throws(any Error) { try await HamvarService.KeyboardService.run() } }
