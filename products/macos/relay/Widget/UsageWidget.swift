public import AppIntents
internal import ColorUI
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

    private var entries: [UsageEntry] {
        do { return try UsageFile.shared?.entries() ?? [] } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: String(describing: Self.self)).error("usage not read: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    func placeholder(in _: Context) -> UsageEntry { .sample }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (UsageEntry) -> Void) { completion(context.isPreview ? previewValue : currentValue()) }

    func getTimeline(in _: Context, completion: @escaping @Sendable (Timeline<UsageEntry>) -> Void) { completion(Timeline(entries: entries.timeline(at: .now), policy: .never)) }

    func currentValue() -> UsageEntry { entries.current(at: .now) }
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
    let state: UsageEntry.Meter.State

    var body: some View {
        let percentage = meter.fraction.formattedUse(in: locale)
        let reading: (value: Double, label: Text, reset: Date?, tint: Color, opacity: Double) =
            switch state {
            case .current: (meter.fraction, Text(percentage), meter.resetsAt, UsageEntry.Meter.tint(for: meter.fraction), 1)
            case .previous: (meter.fraction, Text("Previous \(percentage)"), nil, .secondary, 0.5)
            case .reset: (0, Text("Reset"), nil, .secondary, 0.5)
            }
        Gauge(value: min(reading.value, 1)) {
            HStack(spacing: 4) {
                Text(meter.name)
                Spacer(minLength: 0)
                reading.reset.map { reset in
                    Text(reset, style: .relative).foregroundStyle(.secondary).multilineTextAlignment(.trailing).accessibilityLabel(Text("Resets in \(reset, style: .relative)"))
                }
                reading.label.monospacedDigit()
            }.font(.caption).lineLimit(1)
        }.gaugeStyle(.accessoryLinearCapacity).tint(reading.tint).opacity(reading.opacity).widgetAccentable()
    }
}

private struct AccountView: View {
    let account: UsageEntry.Account
    let date: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(account.service).font(.headline)
                account.plan.map { plan in Text(plan).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                account.balance.map { balance in Text(balance).font(.caption).monospacedDigit() }
            }.lineLimit(1)
            switch account.meters {
            case _ where account.needsSignIn: Label("Sign-in required", systemImage: "person.crop.circle.badge.exclamationmark").font(.caption).foregroundStyle(.secondary)
            case [] where account.balance == nil: Text("Usage unavailable").font(.caption).foregroundStyle(.secondary)
            case let meters: ForEach(meters) { meter in MeterView(meter: meter, state: meter.state(at: date)) }
            }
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
            switch shown {
            case []: Label("Open Relay to show usage", systemImage: "gauge.with.dots.needle.0percent").font(.callout).foregroundStyle(.secondary)
            case let accounts: ForEach(accounts) { account in AccountView(account: account, date: entry.date) }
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
