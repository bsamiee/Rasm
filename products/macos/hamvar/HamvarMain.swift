internal import Hamvar
internal import Hosting
internal import ServiceManagement

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum HamvarMain {
    @MainActor static func main() {
        switch CommandLine.arguments.dropFirst() {
        case ["--refresh-services"]:
            var lifecycle = AppLifecycle(scopes: [Self.self], observability: .inherited) { [] }
            lifecycle.loginItems = { items in
                items.filter { service in
                    switch service.kind {
                    case .daemon: service.status == .enabled
                    case .agent, .loginItem, .mainApp: false
                    }
                }
            }
            lifecycle.registrationResults = { _ in }
            lifecycle.main()
        default: Hamvar.Application.main()
        }
    }
}
