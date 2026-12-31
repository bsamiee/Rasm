internal import Accessibility
internal import Algorithms
public import Foundation
internal import Search
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct SearchLocaleReader<Content: View>: View {
    @Environment(\.locale) private var locale

    @State private var snapshot: Locale?
    @State private var observation: (center: NotificationCenter, token: NotificationCenter.ObservationToken)?

    private let center: NotificationCenter
    private let current: @MainActor () -> Locale
    private let content: (Locale) -> Content

    init(center: NotificationCenter = .default, current: @escaping @MainActor () -> Locale = { .current }, @ContentBuilder content: @escaping (Locale) -> Content) {
        (self.center, self.current, self.content) = (center, current, content)
    }

    var body: some View {
        let source = locale == .autoupdatingCurrent ? center : nil
        let fixed = source.flatMap { $0 === observation?.center ? snapshot : nil } ?? locale.fixedForSearch
        content(fixed).environment(\.locale, fixed).onAppear { observe(source) }.onChange(of: source) { _, source in observe(source) }.onDisappear(perform: stop)
    }

    private func observe(_ source: NotificationCenter?) {
        stop()
        let (output, read) = ($snapshot, current)
        observation = source.map { center in
            let token = center.addObserver(of: Locale.self, for: .currentLocaleDidChange) { _ in output.wrappedValue = read().fixedForSearch }
            return (center, token)
        }
        snapshot = source.map { _ in read().fixedForSearch }
    }

    private func stop() {
        observation.take().map { active in active.center.removeObserver(active.token) }
        snapshot = nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityNotification.Announcement {
    init(highlighting title: String, at index: Int, of count: Int, in locale: Locale) {
        let resource = LocalizedStringResource("\(title), \(index + 1) of \(count)", locale: locale, bundle: .module)
        var text = AttributedString(localized: resource)
        text.accessibilitySpeechAnnouncementPriority = .high
        self.init(text)
    }
}

extension Bundle {
    public var offeredLanguages: [Locale] {
        localizations.filter { language in language != "Base" }.map(Locale.init(identifier:)).sorted(using: KeyPathComparator(\.nativeName, comparator: .localizedStandard))
    }
}

extension Calendar {
    package var weekdays: [Int] { Array(chain(firstWeekday...weekdaySymbols.count, 1..<firstWeekday)) }

    package func days(inWeekContaining date: Date) -> [Date] {
        dateInterval(of: .weekOfYear, for: date).map { week in
            Array(
                sequence(state: week.start) { instant -> Date? in
                    let day = instant < week.end ? dateInterval(of: .day, for: instant) : nil
                    let start = day.flatMap { $0.end > instant ? $0.start : nil }
                    instant = day?.end ?? week.end
                    return start
                })
        } ?? []
    }
}

extension EnvironmentValues {
    package var displayedCalendar: Calendar {
        let configured = calendar
        var displayed = configured
        (displayed.locale, displayed.timeZone) = (locale, timeZone)
        (displayed.firstWeekday, displayed.minimumDaysInFirstWeek) = (configured.firstWeekday, configured.minimumDaysInFirstWeek)
        return displayed
    }
}

extension Locale { public var nativeName: String { localizedString(forIdentifier: identifier) ?? identifier } }

extension LocalizedStringResource {
    package func resolved(in locale: Locale) -> String {
        var resource = self
        resource.locale = locale
        return String(localized: resource)
    }
}
