public import AppIntents
internal import ColorStyles
internal import Foundation
public import SwiftUI
public import WidgetKit
internal import os

// --- [INTENTS] -------------------------------------------------------------------------

public struct UsagePresenter: Sendable {
    fileprivate let present: @MainActor @Sendable () -> Void

    public init(_ present: @escaping @MainActor @Sendable () -> Void) { self.present = present }
}

public struct ShowUsageIntent: AppIntent {
    public static let allowedExecutionTargets: IntentExecutionTargets = .main
    public static let supportedModes: IntentModes = [.background]
    public static let title: LocalizedStringResource = "Show Usage"
    public static let description: IntentDescription? = IntentDescription("Opens the menu with the usage of every account.")

    @Dependency private var presenter: UsagePresenter

    public init() {}

    @MainActor public func perform() -> some IntentResult {
        presenter.present()
        return .result()
    }
}

// --- [PROVIDERS] -----------------------------------------------------------------------

struct UsageProvider: TimelineProvider, ControlValueProvider {
    let previewValue = UsageEntry.sample

    private var timeline: [UsageEntry] {
        do { return try (UsageFile.shared?.entries() ?? []).timeline(at: .now) } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "UsageProvider").error("usage not read: \(String(describing: error), privacy: .public)")
            return [UsageEntry]().timeline(at: .now)
        }
    }

    func placeholder(in _: Context) -> UsageEntry { .sample }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (UsageEntry) -> Void) { completion(context.isPreview ? .sample : timeline.first ?? .sample) }

    func getTimeline(in _: Context, completion: @escaping @Sendable (Timeline<UsageEntry>) -> Void) { completion(Timeline(entries: timeline, policy: .never)) }

    func currentValue() -> UsageEntry { timeline.first ?? .sample }
}

// --- [VIEWS] ---------------------------------------------------------------------------

extension UsageEntry.Meter {
    public static func tint(for fraction: Double, accent: Color = .accentColor) -> Color {
        let color: Color =
            switch fraction {
            case 1...: .red
            case 0.9...: .yellow
            default: accent
            }
        return color.adjusted(.when(.dark, contrast: .standard, .mix(with: .white, ratio: 0.3)))
    }
}

private struct MeterView: View {
    @Environment(\.locale) private var locale
    let meter: UsageEntry.Meter

    var body: some View {
        Gauge(value: min(meter.fraction, 1)) {
            HStack(spacing: 4) {
                Text(meter.name)
                Spacer(minLength: 0)
                meter.resetsAt.map { reset in
                    Text(reset, style: .relative).foregroundStyle(.secondary).multilineTextAlignment(.trailing).accessibilityLabel(Text("Resets in \(reset, style: .relative)"))
                }
                Text(meter.fraction.formattedUse(in: locale)).monospacedDigit()
            }.font(.caption).lineLimit(1)
        }.gaugeStyle(.accessoryLinearCapacity).tint(meter.isCurrent ? UsageEntry.Meter.tint(for: meter.fraction) : .secondary).opacity(meter.isCurrent ? 1 : 0.5).widgetAccentable()
    }
}

private struct AccountView: View {
    let account: UsageEntry.Account

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(account.service).font(.headline)
                account.plan.map { plan in Text(plan).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                account.balance.map { balance in Text(balance).font(.caption).monospacedDigit() }
            }.lineLimit(1)
            account.needsSignIn ? Label("Sign-in required", systemImage: "person.crop.circle.badge.exclamationmark").font(.caption).foregroundStyle(.secondary) : nil
            ForEach(account.needsSignIn ? [] : account.meters) { meter in MeterView(meter: meter) }
        }.accessibilityElement(children: .combine)
    }
}

private struct UsageView: View {
    @Environment(\.widgetFamily) private var family
    let entry: UsageEntry

    private var shown: [UsageEntry.Account] {
        switch family {
        case .systemSmall: (entry.highest?.account ?? entry.accounts.first).map { account in [account] } ?? []
        default: entry.accounts
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch shown.isEmpty {
            case true: Label("Open Relay to show usage", systemImage: "gauge.with.dots.needle.0percent").font(.callout).foregroundStyle(.secondary)
            case false: ForEach(shown) { account in AccountView(account: account) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).containerBackground(.background, for: .widget)
    }
}

// --- [WIDGETS] -------------------------------------------------------------------------

struct UsageWidget: Widget {
    nonisolated static let kind = String(describing: Self.self)

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: UsageProvider()) { entry in UsageView(entry: entry) }.configurationDisplayName("Usage").description(
            "Shows how much of its limits each active account has used."
        ).supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct UsageControl: ControlWidget {
    nonisolated static let kind = String(describing: Self.self)

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: UsageProvider()) { entry in
            ControlWidgetButton(action: ShowUsageIntent()) {
                Label {
                    Text(entry.highest.map { account, meter in "\(account.service) \(meter.fraction.formattedUse(in: .current))" } ?? "No Usage")
                } icon: {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                }
            }
        }.displayName("Usage").description("Shows the highest use of your active accounts and opens the menu.")
    }
}

public struct RelayWidgets: WidgetBundle {
    public init() {}

    public var body: some Widget {
        UsageWidget()
        UsageControl()
    }
}
