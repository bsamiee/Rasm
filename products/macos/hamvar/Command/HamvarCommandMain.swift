internal import HamvarCommand

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main enum HamvarCommandMain { static func main() async { await HamvarCommand.Command.launch() } }
