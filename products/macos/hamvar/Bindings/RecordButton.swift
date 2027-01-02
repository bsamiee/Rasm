internal import CasePathsCore
internal import Color
internal import CoreGraphics
private import Desktop
internal import Foundation
internal import InputMapping
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct RecordButton: View {
    let target: RecordingTarget

    @Environment(Session.self) private var session
    @State private var request: UUID?

    var body: some View {
        let input = session.input
        let active = input.recording == request ? request : nil
        let hint: LocalizedStringResource =
            switch target {
            case .find: "Perform an input to find its binding or create one"
            case .replace: "Replace the entire trigger and its required modifiers with the next input"
            case .member: "Replace only this input in the chord or sequence"
            case .append: "Add a binding to this rule using the next input"
            case .macro: "Record a trigger for this macro or open the binding that already uses it"
            }
        let state: (symbol: String, tone: SolvedColorScheme.Role, title: LocalizedStringResource, help: LocalizedStringResource, action: () -> Void) =
            active == nil
            ? ("record.circle", .secondary, "Record", hint, { request = input.record(target) }) : ("stop.circle.fill", .info, "Stop", "Perform a trigger, including Escape, or press Stop", stop)
        Button(state.title, systemImage: state.symbol, action: state.action).buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(state.tone).help(state.help).background {
            active.map { active in SwiftUI.Color.clear.onScreenFrameChange { frame in input.placeStop(frame?.applying(.quartzToAppKit), for: active) }.id(active) }
        }.onChange(of: target[case: \.member]?.1, stop).onDisappear(perform: stop)
    }

    private func stop() { session.input.stopRecording(request) }
}
