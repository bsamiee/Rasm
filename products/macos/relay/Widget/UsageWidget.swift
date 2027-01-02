public import AppIntents
internal import ColorUI
private import Files
internal import Foundation
public import SwiftUI
public import WidgetKit
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INTENTS]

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

// --- [PROVIDERS]

struct UsageConfiguration: WidgetConfigurationIntent { static let title: LocalizedStringResource = "Usage" }

struct UsageProvider: AppIntentTimelineProvider, ControlValueProvider {
    let previewValue = UsageEntry.sample

    private var entries: [UsageEntry] {
        do throws(FileError) { return try CodableFile<[UsageEntry]>([UsageEntry].location()).read() ?? [] } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: String(describing: Self.self)).error("usage not read: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    func placeholder(in _: Context) -> UsageEntry { previewValue }

    func snapshot(for _: UsageConfiguration, in context: Context) -> UsageEntry { context.isPreview ? previewValue : currentValue() }

    func timeline(for _: UsageConfiguration, in _: Context) -> Timeline<UsageEntry> { Timeline(entries: entries.timeline(at: .now), policy: .never) }

    func relevance() -> WidgetRelevance<UsageConfiguration> { WidgetRelevance([.init(configuration: UsageConfiguration(), group: .automatic)]) }

    func currentValue() -> UsageEntry { entries.current(at: .now) }
}

// --- [VIEWS]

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

private struct AccountView: View {
    @Environment(\.locale) private var locale
    let account: UsageEntry.Account
    let date: Date
    let compact: Bool

    private func gauge(_ meter: UsageEntry.Meter) -> some View {
        let percentage = meter.fraction.formattedUse(in: locale)
        let reading: (value: Double, label: Text, reset: Date?, tint: Color, opacity: Double) =
            switch meter.state(at: date) {
            case .current: (meter.fraction, Text(percentage), meter.resetsAt, UsageEntry.Meter.tint(for: meter.fraction), 1)
            case .previous: (meter.fraction, Text("Previous \(percentage)"), nil, .secondary, 0.5)
            case .reset: (0, Text("Reset"), nil, .secondary, 0.5)
            }
        return Gauge(value: min(reading.value, 1)) {
            HStack(spacing: 4) {
                Text(meter.name).layoutPriority(1)
                Spacer(minLength: 0)
                reading.reset.map { reset in
                    Text(reset, style: .relative).foregroundStyle(.secondary).multilineTextAlignment(.trailing).accessibilityLabel(Text("Resets in \(reset, style: .relative)"))
                }
                reading.label.monospacedDigit().fixedSize()
            }.font(.caption).lineLimit(1)
        }.gaugeStyle(.accessoryLinearCapacity).tint(reading.tint).opacity(reading.opacity).widgetAccentable()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(account.service).font(.headline).layoutPriority(1)
                account.plan.map { plan in Text(plan).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                account.balance.map { balance in Text(balance).font(.caption).monospacedDigit().fixedSize() }
            }.lineLimit(1)
            switch account.meters {
            case _ where account.needsSignIn: Label("Sign-in required", systemImage: "person.crop.circle.badge.exclamationmark").font(.caption).foregroundStyle(.secondary)
            case [] where account.balance == nil: Text("Usage unavailable").font(.caption).foregroundStyle(.secondary)
            case let meters where compact: (account.highest(at: date) ?? meters.first).map(gauge)
            case let meters: ForEach(meters, content: gauge)
            }
        }.accessibilityElement(children: .combine)
    }
}

private struct UsageView: View {
    @Environment(\.widgetFamily) private var family
    let entry: UsageEntry

    var body: some View {
        let shown = family == .systemSmall ? (entry.highest?.account ?? entry.accounts.first).map { [$0] } ?? [] : entry.accounts
        Group {
            switch shown {
            case []: Label("Open Relay to show usage", systemImage: "gauge.with.dots.needle.0percent").font(.callout).foregroundStyle(.secondary)
            case let entries:
                ViewThatFits(in: .vertical) {
                    grid(entries, columns: 1)
                    grid(entries, columns: 2)
                    grid(entries, columns: 2, compact: true)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).containerBackground(.background, for: .widget)
    }

    private func grid(_ accounts: [UsageEntry.Account], columns: Int, compact: Bool = false) -> some View {
        let rows = (accounts.count + columns - 1) / columns
        return Grid(alignment: .topLeading) {
            ForEach(0..<rows, id: \.self) { row in
                GridRow { ForEach(accounts.dropFirst(row * columns).prefix(columns)) { account in AccountView(account: account, date: entry.date, compact: compact) } }
            }
        }
    }
}

// --- [WIDGETS]

struct UsageWidget: Widget {
    nonisolated static let kind = String(describing: Self.self)

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: UsageConfiguration.self, provider: UsageProvider()) { entry in UsageView(entry: entry) }.configurationDisplayName("Usage").description(
            "Shows how much of its limits each active account has used."
        ).supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .systemExtraLargePortrait])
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
