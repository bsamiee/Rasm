public import AppKit
internal import Encoding
public import Foundation
public import UniformTypeIdentifiers

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSSavePanel {
    public func selectURL(
        for document: URL, allowing types: [UTType]? = nil, prompt: LocalizedStringResource? = nil, message: LocalizedStringResource? = nil, name: String? = nil, level: NSWindow.Level? = nil,
        attachedTo window: NSWindow? = nil, locale: Locale = .autoupdatingCurrent
    ) async throws(CancellationError) -> URL {
        try await present(for: document, types: types, prompt: prompt, message: message, name: name, level: level, window: window, locale: locale)
        return try CancellationError.require(url, or: CancellationError())
    }

    fileprivate func present(
        for document: URL, types: [UTType]?, prompt: LocalizedStringResource?, message: LocalizedStringResource?, name: String?, level: NSWindow.Level?, window: NSWindow?, locale: Locale
    ) async throws(CancellationError) {
        func localized(_ resource: LocalizedStringResource) -> String {
            var value = resource
            value.locale = locale
            return String(localized: value)
        }
        directoryURL = document.deletingLastPathComponent()
        allowedContentTypes = types ?? UTType(filenameExtension: document.pathExtension).map { [$0] } ?? allowedContentTypes
        self.prompt = prompt.map(localized) ?? self.prompt
        self.message = message.map(localized) ?? self.message
        nameFieldStringValue = name ?? nameFieldStringValue
        self.level = level ?? self.level
        let response =
            switch window {
            case let parent?: await beginSheetModal(for: parent)
            case nil: await begin()
            }
        try CancellationError.require(response == .OK, CancellationError())
    }
}

extension NSOpenPanel {
    public func selectURLs(
        for document: URL, allowing types: [UTType]? = nil, prompt: LocalizedStringResource? = nil, message: LocalizedStringResource? = nil, level: NSWindow.Level? = nil,
        attachedTo window: NSWindow? = nil, locale: Locale = .autoupdatingCurrent
    ) async throws(CancellationError) -> [URL] {
        allowsMultipleSelection = true
        try await present(for: document, types: types, prompt: prompt, message: message, name: nil, level: level, window: window, locale: locale)
        return urls
    }
}
