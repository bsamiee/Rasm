public import Foundation

// --- [VALUES] --------------------------------------------------------------------------

private let decimal = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
private let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FormatStyle where Self == FloatingPointFormatStyle<Double> { public static var roundTripping: Self { decimal } }

extension FormatStyle where Self == Date.ISO8601FormatStyle { public static var fractionalISO8601: Self { timestamp } }
