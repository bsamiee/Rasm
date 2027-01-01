private import CoreServices.CarbonCore
private import Encoding
internal import Foundation
internal import HamvarIntents

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated class ScriptCommand: NSScriptCommand {
    @MainActor static var receive: (@MainActor (Commands.Request) async throws(any Error) -> Void)?

    fileprivate var request: Commands.Request? { nil }
    fileprivate var name: String? { directParameter as? String }

    override func performDefaultImplementation() -> Any? {
        let parameters = request
        do {
            let request = try CommandError.require(parameters, or: .parameters)
            try MainActor.assumeIsolated {
                let command = try CommandError.require(NSScriptCommand.current(), or: .unavailable)
                command.suspendExecution()
                Task { @MainActor in
                    defer { command.resumeExecution(withResult: nil) }
                    do {
                        let dispatch = try CommandError.require(ScriptCommand.receive, or: .unavailable)
                        try await dispatch(request)
                    } catch {
                        command.scriptErrorNumber = Int(error is CancellationError ? userCanceledErr : errAEEventNotHandled)
                        command.scriptErrorString = error.localizedDescription
                    }
                }
            }
        } catch {
            scriptErrorNumber = Int(parameters == nil ? errAEWrongDataType : errAEEventNotHandled)
            scriptErrorString = error.localizedDescription
        }
        return nil
    }
}

@objc(RunActionCommand) nonisolated final class RunActionCommand: ScriptCommand { override var request: Commands.Request? { name.map { .run(.actions, $0) } } }

@objc(RunMacroCommand) nonisolated final class RunMacroCommand: ScriptCommand { override var request: Commands.Request? { name.map { .run(.macros, $0) } } }

@objc(ShowPanelCommand) nonisolated final class ShowPanelCommand: ScriptCommand { override var request: Commands.Request? { .panel } }

@objc(SetVariableCommand) nonisolated final class SetVariableCommand: ScriptCommand {
    override var request: Commands.Request? { name.flatMap { name in (evaluatedArguments?["value"] as? Int).map { .variable(name, $0) } } }
}

@objc(SelectConfigurationCommand) nonisolated final class SelectConfigurationCommand: ScriptCommand { override var request: Commands.Request? { name.map { .run(.configurations, $0) } } }
