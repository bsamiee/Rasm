public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Bundle {
    public var offeredLanguages: [Locale] {
        localizations.filter { language in language != "Base" }.map(Locale.init(identifier:)).sorted(using: KeyPathComparator(\.nativeName, comparator: .localizedStandard))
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
