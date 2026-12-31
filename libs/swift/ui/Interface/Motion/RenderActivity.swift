internal import Algorithms
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderActivity: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var saving: RenderActivity = .throttled(hz: 60)
        public var hot: RenderActivity = .throttled(hz: 30)
        public var critical: RenderActivity = .throttled(hz: 15)

        public func activity(under load: PowerMonitor.Load) -> RenderActivity {
            switch load {
            case .nominal: .active
            case .saving: saving
            case .hot: hot
            case .critical: critical
            }
        }
    }

    case active
    case throttled(hz: Int)
    case paused

    public var isPaused: Bool { self == .paused }

    public var effectiveHz: Int? {
        switch self {
        case .active: nil
        case .throttled(let hz): max(1, hz)
        case .paused: 0
        }
    }

    public var frameInterval: TimeInterval? { effectiveHz.flatMap { hz in hz > 0 ? 1.0 / Double(hz) : nil } }

    public func merged(with other: Self) -> Self {
        switch (self, other) {
        case (.paused, _), (_, .paused): .paused
        case (.throttled(let lhs), .throttled(let rhs)): .throttled(hz: max(1, min(lhs, rhs)))
        case (.throttled(let hz), .active), (.active, .throttled(let hz)): .throttled(hz: max(1, hz))
        case (.active, .active): .active
        }
    }
}

public struct ActivityTimelineView<Schedule: TimelineSchedule, Content: View>: View {
    @Environment(\.renderActivity) private var renderActivity

    private let schedule: Schedule
    private let content: (TimelineViewDefaultContext) -> Content

    public init(_ schedule: Schedule, @ContentBuilder content: @escaping (TimelineViewDefaultContext) -> Content) { (self.schedule, self.content) = (schedule, content) }

    public var body: some View { TimelineView(PausedTimelineSchedule(base: schedule, isPaused: renderActivity.isPaused, minimumInterval: renderActivity.frameInterval), content: content) }
}

struct PausedTimelineSchedule<Base: TimelineSchedule>: TimelineSchedule {
    let base: Base
    let isPaused: Bool
    var minimumInterval: TimeInterval?

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        switch (isPaused, minimumInterval) {
        case (true, _): return AnySequence(CollectionOfOne(startDate))
        case (false, nil): return AnySequence(base.entries(from: startDate, mode: mode))
        case (false, let interval?):
            let dates = base.entries(from: startDate, mode: mode).lazy.reductions((next: Date.distantPast, date: Date?.none)) { state, date in
                date >= state.next ? (date.addingTimeInterval(interval), date) : (state.next, nil)
            }
            return AnySequence(dates.compactMap(\.1))
        }
    }
}

extension PausedTimelineSchedule: Sendable where Base: Sendable {}

struct AmbientCycle<Content: View, Still: View>: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme.progress.reducedOpacity) private var reducedOpacity

    let period: TimeInterval
    var rest: Double = 0
    @ContentBuilder let content: (Double) -> Content
    @ContentBuilder let still: () -> Still

    var body: some View {
        switch (motionPolicy, renderActivity.isPaused, period.positiveFinite) {
        case (.system, false, let period?): PhaseAnimator([0.0, 1.0], content: content) { phase in phase == 1 ? .linear(duration: period) : nil }.id(period)
        case (.reduced, false, let period?):
            PhaseAnimator([1.0, min(1, max(0, reducedOpacity))]) { opacity in
                still().opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: period / 2)
            }.id(period)
        case (.system, true, _): content(rest)
        case (_, _, _): still()
        }
    }
}

package struct RenderLoad: DynamicProperty {
    @Environment(\.renderActivity) private var inherited
    @Environment(\.powerMonitor) private var monitor
    @Environment(\.renderActivityPolicy) private var policy
    @Environment(\.systemPrefersReducedResourceUsage) private var prefersReducedUsage

    package init() {}

    @MainActor package var resolved: (load: PowerMonitor.Load, activity: RenderActivity) {
        let load = (monitor ?? PowerMonitor.shared).load(prefersReducedUsage: prefersReducedUsage)
        return (load, inherited.merged(with: policy.activity(under: load)))
    }
}

private struct RenderActivityModifier: ViewModifier {
    var load = RenderLoad()
    let activity: RenderActivity

    func body(content: Content) -> some View { content.environment(\.renderActivity, activity.merged(with: load.resolved.activity)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var renderActivity: RenderActivity = .active
    @Entry public var renderActivityPolicy = RenderActivity.Policy()
}

extension View { public func renderActivity(_ activity: RenderActivity = .active) -> some View { modifier(RenderActivityModifier(activity: activity)) } }
