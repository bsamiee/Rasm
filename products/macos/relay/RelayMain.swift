internal import AppIntents
internal import Relay

// --- [TYPES] ---------------------------------------------------------------------------

struct RelayAppIntents: AppIntentsPackage { static var includedPackages: [any AppIntentsPackage.Type] { [RelayIntents.self] } }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum RelayMain { @MainActor static func main() { runRelay() } }
