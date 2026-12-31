internal import Accessibility
internal import Algorithms
internal import AppKit
internal import Concurrency
internal import Encoding
public import Foundation
public import Interface
internal import MemberwiseInit
internal import Observation
public import Privacy
public import SwiftUI
internal import Symbols

// --- [TYPES] ---------------------------------------------------------------------------

public struct PermissionList: View {
    @MemberwiseInit(.public) public struct Item: Identifiable, Sendable {
        @Init(label: "_") public let permission: Permission
        @Init(default: nil) public let title: LocalizedStringResource?
        @Init(default: nil) public let reason: LocalizedStringResource?
        public let symbol: SymbolSource

        public var id: Permission { permission }
    }

    private let items: [Item]
    private let forResponsibleProcess: Bool
    private let isCurrent: @MainActor () -> Bool

    public init(_ items: [Item], forResponsibleProcess: Bool = false, isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.items = items.uniqued(on: \.id)
        (self.forResponsibleProcess, self.isCurrent) = (forResponsibleProcess, isCurrent)
    }

    public var body: some View {
        items.isEmpty ? nil : ForEach(CollectionOfOne(forResponsibleProcess), id: \.self) { _ in Rows(list: self) }
    }
}

struct PermissionAccess: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case allow
        case settings

        var titles: (idle: LocalizedStringResource, running: LocalizedStringResource) {
            switch self {
            case .allow: (LocalizedStringResource("Allow", bundle: .module), LocalizedStringResource("Requesting…", bundle: .module))
            case .settings: (LocalizedStringResource("Open System Settings", bundle: .module), LocalizedStringResource("Opening…", bundle: .module))
            }
        }
    }

    enum Attempt: Equatable, Sendable {
        case submitted(Action)
        case unanswered(PrivacyError)
        case unopened
    }

    private(set) var reading: Permission.Status?
    private(set) var decision: Permission.Status?
    var attempt: Attempt?

    var title: LocalizedStringResource {
        switch reading {
        case nil: LocalizedStringResource("Checking access", bundle: .module)
        case .granted?: LocalizedStringResource("Allowed", bundle: .module)
        case .denied?: LocalizedStringResource("Denied", bundle: .module)
        case .notDetermined?: LocalizedStringResource("Undecided", bundle: .module)
        case .restricted?: LocalizedStringResource("Restricted", bundle: .module)
        case .unavailable?: LocalizedStringResource("Access unavailable", bundle: .module)
        }
    }

    mutating func observe(_ status: Permission.Status) {
        let isSameQuestion = status == .unavailable || status == decision || (decision == .notDetermined && status == .denied)
        (reading, decision, attempt) = (status, status == .unavailable ? decision : status, isSameQuestion ? attempt : nil)
    }

    mutating func conclude(with outcome: Attempt?) { attempt = attempt.map { attempt in outcome ?? attempt } }

    func action(for permission: Permission) -> Action? {
        switch (reading, attempt) {
        case (nil, _), (.granted?, _), (.restricted?, _), (.unavailable?, _): nil
        case (.denied?, .submitted(let action)?), (.notDetermined?, .submitted(let action)?): action
        case (.notDetermined?, nil): permission.isRequestable ? .allow : .settings
        case (.denied?, _), (.notDetermined?, .some): .settings
        }
    }

    func guidance(for subject: String) -> String? {
        switch attempt {
        case .unanswered(let error)?: error.recoverySuggestion
        case .unopened?: String(localized: "Couldn’t open System Settings. Open System Settings and turn on \(subject) under Privacy & Security.", bundle: .module)
        case .submitted?, nil: nil
        }
    }

    func announcement(about subject: String, since previous: Self?) -> String? {
        switch (reading, previous?.decision) {
        case (.granted?, .denied?), (.granted?, .notDetermined?), (.granted?, .restricted?): String(localized: "\(subject) allowed", bundle: .module)
        case (_, .some) where attempt == .unopened && previous?.attempt != .unopened: String(localized: "Couldn’t open System Settings for \(subject).", bundle: .module)
        default: nil
        }
    }
}

@MainActor @Observable final class PermissionObservation {
    @MainActor struct Entry {
        var access = PermissionAccess()
        let run = ActionRun()
    }

    var entries: [Permission: Entry] = [:]
    var isReporting = false
    private(set) var unobserved: Set<Permission> = []
    private(set) var refreshes = 0
    private let turns = AsyncLock()

    isolated deinit { entries.values.forEach { entry in entry.run.cancel() } }

    func follow(_ permissions: Set<Permission>) async {
        _ = try? await turns.withLock { () async throws(CancellationError) -> Void in
            entries.filter { entry in !permissions.contains(entry.key) }.values.forEach { entry in entry.run.cancel() }
            entries = Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, entries[permission] ?? Entry()) })
            let activation = NotificationCenter.default.addObserver(for: NSApplication.DidBecomeActiveMessage.self) { [weak self] _ in self?.refreshes += 1 }
            defer { NotificationCenter.default.removeObserver(activation) }
            await Self.read(permissions) { readings, unobserved in
                readings.forEach { permission, status in self.entries[permission]?.access.observe(status) }
                (self.unobserved, self.isReporting) = (unobserved, self.isReporting || !Task.isCancelled)
            }
            try await Task.waitForCancellation()
        }
    }

    @concurrent private nonisolated static func read(
        _ permissions: Set<Permission>, reporting report: @MainActor @Sendable ([Permission: Permission.Status], Set<Permission>) -> Void
    ) async {
        do throws(PrivacyError) {
            let (changes, unobserved) = try Permission.observe(permissions)
            await changes.forEach { readings in await report(readings, unobserved) }
        } catch { await report(Dictionary(uniqueKeysWithValues: permissions.lazy.map { permission in (permission, permission.status()) }), permissions) }
    }

    func conclude(_ permission: Permission, with outcome: PermissionAccess.Attempt?) {
        entries[permission]?.access.conclude(with: outcome)
        refreshes += 1
    }
}

extension PermissionList {
    private struct Rows: View {
        private struct Reading: Equatable {
            let permissions: Set<Permission>
            let refreshes: Int
        }

        @Environment(\.panelPresentation) private var panelPresentation
        @Environment(\.windowObserver) private var windowObserver
        @State private var observation = PermissionObservation()

        let list: PermissionList

        var body: some View {
            let isPresented = list.isCurrent() && panelPresentation?.wrappedValue != false && windowObserver?.isVisible != false && windowObserver?.isMiniaturized != true
            let reading = isPresented ? Reading(permissions: Set(list.items.lazy.map(\.permission)), refreshes: observation.refreshes) : nil
            ForEach(list.items) { item in
                Row(item: item, list: list, observation: observation, isPresented: isPresented).task(id: reading) {
                    switch reading {
                    case let reading?: await observation.follow(reading.permissions)
                    case nil: observation.isReporting = false
                    }
                }
            }
        }
    }

    private struct Row: View {
        @Environment(\.motionPolicy) private var motionPolicy
        @Environment(\.openURL) private var openURL
        @Environment(\.renderActivity) private var renderActivity
        @Environment(\.theme) private var theme
        @AccessibilityFocusState private var isSubjectFocused: Bool
        @AccessibilityFocusState private var isActionFocused: Bool
        @State private var bounces = 0
        @State private var isInViewport = true

        let item: Item
        let list: PermissionList
        let observation: PermissionObservation
        let isPresented: Bool

        var body: some View {
            let entry = observation.entries[item.permission]
            let access = entry?.access ?? PermissionAccess()
            let action = access.action(for: item.permission)
            let title = item.title ?? item.permission.title
            let subject = String(localized: title)
            let animates = motionPolicy.permitsMotion && !renderActivity.isPaused
            let isVisible = isPresented && isInViewport && observation.isReporting && !renderActivity.isPaused
            LabeledContent {
                HStack(spacing: theme.spacing.sm) {
                    switch access.reading {
                    case .granted?:
                        Label(access.title, systemImage: "checkmark.circle.fill").foregroundStyle(theme.colors.success).symbolEffect(.bounce, options: .nonRepeating, value: bounces)
                            .symbolEffectsRemoved(!animates).accessibilityHidden(true)
                    case nil, .denied?, .notDetermined?, .restricted?, .unavailable?:
                        action == .allow ? nil : Text(access.title).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                        entry.flatMap { entry in action.map { action in button(action, for: subject, run: entry.run, animates: animates) } }
                    }
                }.motionAnimation(.micro, value: access.reading, fallback: .fade).onScrollVisibilityChange(threshold: .leastNonzeroMagnitude) { isInside in isInViewport = isInside }
            } label: {
                Label {
                    Text(title).foregroundStyle(theme.colors.primary)
                    Group {
                        item.reason.map { reason in Text(reason) }
                        action.flatMap { _ in access.guidance(for: subject) }.map { guidance in Text(guidance) }
                        observation.unobserved.contains(item.permission) ? Text(LocalizedStringResource("Status updates when you return to this app.", bundle: .module)) : nil
                    }.foregroundStyle(theme.colors.secondary)
                } icon: {
                    Glyph(item.symbol).accessibilityHidden(true)
                }.accessibilityElement(children: .combine).accessibilityValue(Text(access.title)).accessibilityFocused($isSubjectFocused)
            }.accessibilityElement(children: .contain).onChange(of: isVisible ? access : nil) { previous, current in
                let announcement = current?.announcement(about: subject, since: previous)
                announcement.map { message in AccessibilityNotification.Announcement(message) }?.post()
                bounces += announcement != nil && action == nil && animates ? 1 : 0
            }.onChange(of: action == nil) { isSubjectFocused = isSubjectFocused || isActionFocused }
        }

        private func button(_ action: PermissionAccess.Action, for subject: String, run: ActionRun, animates: Bool) -> some View {
            let titles = action.titles
            return AsyncActionButton(run.isRunning && !animates ? titles.running : titles.idle, run: run, action: submission(of: action))
                .transformEnvironment(\.actionPresentation) { presentation in presentation.indicator = animates ? presentation.indicator : nil }
                .accessibilityLabel(Text(LocalizedStringResource("\(subject), \(String(localized: titles.idle))", bundle: .module))).accessibilityFocused($isActionFocused)
        }

        private func submission(of action: PermissionAccess.Action) -> @MainActor () async throws(CancellationError) -> Void {
            let permission = item.permission
            return { [weak observation = observation, list, openURL] () async throws(CancellationError) in
                try CancellationError.require(list.isCurrent(), .cancelled)
                observation?.entries[permission]?.access.attempt = .submitted(action)
                let outcome: PermissionAccess.Attempt? =
                    switch action {
                    case .allow: await Permission.request([permission], forResponsibleProcess: list.forResponsibleProcess).first.map(PermissionAccess.Attempt.unanswered)
                    case .settings: await withCheckedContinuation { reply in openURL(permission.settingsURL) { isAccepted in reply.resume(returning: isAccepted ? nil : .unopened) } }
                    }
                try CancellationError.require(list.isCurrent() && !Task.isCancelled, .cancelled)
                observation?.conclude(permission, with: outcome)
            }
        }
    }
}
