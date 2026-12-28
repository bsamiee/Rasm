internal import Compression
public import Foundation
internal import ImageIO
internal import Imaging
internal import OrderedCollections
public import Rendering
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

package struct PictureFolder: Sendable {
    struct Picture: Sendable {
        let source: FieldPicture.Source
        let size: SIMD2<Int>
    }

    private enum Content {
        case bytes(Data)
        case file(URL)
    }

    let title: String
    private let home: URL
    private let inner: String
    private let archive: Archive?
    private let held: [String: Data]
    private let unpacked: URL?

    package init(of url: URL) throws(RenderingError) {
        (title, home, inner, held, unpacked) = (url.deletingPathExtension().lastPathComponent, Self.isFolder(url) ? url : url.deletingLastPathComponent(), "", [:], nil)
        archive = try ["zip", "usdz"].contains(url.pathExtension.lowercased()) ? Archive(contentsOf: url) : nil
    }

    private init(_ folder: Self, title: String? = nil, inner: String? = nil, holding held: [String: Data]? = nil, unpackingTo unpacked: URL? = nil) {
        (home, archive, self.unpacked) = (folder.home, folder.archive, unpacked ?? folder.unpacked)
        (self.title, self.inner, self.held) = (title ?? folder.title, inner ?? folder.inner, held ?? folder.held)
    }

    static func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }

    // --- [FILES]

    var names: [String] {
        let found = archive.map(\.names) ?? FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .producesRelativePathURLs])?.compactMap { file in
            (file as? URL)?.relativePath
        }
        return (found ?? []).filter { name in !name.hasPrefix("__MACOSX/") && !name.split(separator: "/").contains { part in part.hasPrefix(".") || part.utf8.count > 255 } }.sorted()
    }

    func holding(_ pictures: [String: Data]) -> Self { Self(self, holding: pictures) }

    func unpacking(to folder: URL?) -> Self { Self(self, unpackingTo: folder) }

    func titled(_ title: String) -> Self { Self(self, title: title) }

    func beside(_ document: String) -> Self {
        let parts = document.split(separator: "/")
        let stem = parts.last?.split(separator: ".").dropLast().joined(separator: ".") ?? ""
        return Self(self, title: (parts.dropLast() + [stem[...]]).joined(separator: "_"), inner: parts.dropLast().joined(separator: "/"))
    }

    func url(of name: String) -> URL? { archive == nil ? home.appending(path: name) : nil }

    func place(of name: String) -> String? {
        let path = name.replacing("\\", with: "/").replacing("<UDIM>", with: "1001").replacing("<udim>", with: "1001")
        let last = path.split(separator: "/").last.map { part in String(part) } ?? path
        let stated = [path, last, "textures/\(last)"]
        return switch archive {
        case let archive?: ([inner].filter { inner in !inner.isEmpty }.flatMap { inner in stated.map { name in Self.plain("\(inner)/\(name)") } } + stated.map(Self.plain)).first(where: archive.holds)
        case nil: stated.map { name in URL(filePath: name, relativeTo: home.appending(path: inner, directoryHint: .isDirectory)).standardizedFileURL }.first(where: Self.isFile)?.path(percentEncoded: false)
        }
    }

    func data(_ name: String) throws(RenderingError) -> Data? {
        switch try content(name) {
        case .bytes(let data)?: data
        case .file(let url)?: try RenderingError.bridging(as: { _ in .unreadable(url, as: "a file") }) { try Data(contentsOf: url, options: .mappedIfSafe) }
        case nil: nil
        }
    }

    private func content(_ name: String) throws(RenderingError) -> Content? {
        switch (held[name], place(of: name)) {
        case (let data?, _): .bytes(data)
        case (nil, let place?): try archive.map { archive throws(RenderingError) in Content.bytes(try archive.data(place)) } ?? .file(URL(filePath: place))
        case (nil, nil): nil
        }
    }

    private static func isFile(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }

    private static func plain(_ path: String) -> String {
        path.split(separator: "/").reduce(into: [Substring]()) { parts, part in
            switch part {
            case "..": _ = parts.popLast()
            case ".": ()
            default: parts.append(part)
            }
        }.joined(separator: "/")
    }

    // --- [PICTURES]

    func image(_ name: String) throws(RenderingError) -> ImageSource {
        switch try content(name) {
        case .bytes(let data)?: .data(data)
        case .file(let url)?: .file(url)
        case nil: throw .refused(RenderingError.Refusal(.missing, stating: "\(name) is not there"))
        }
    }

    func picture(_ name: String) -> Result<Picture, RenderingError> {
        Result { () throws(RenderingError) in
            let opened = try image(name)
            let facts = try RenderingError.bridging(as: { _ in Self.unreadable(name) }) { try opened.properties() }
            let isTurned = facts.orientation.rawValue > CGImagePropertyOrientation.downMirrored.rawValue
            let source: FieldPicture.Source? =
                switch (opened, unpacked) {
                case (.file(let url), _): .file(url)
                case (_, let folder?): .file(folder.appending(component: unpackedName(name)))
                case (.data(let data), nil): Self.drawn(data).map(FieldPicture.Source.image)
                case (.movie, nil): nil
                }
            return switch source {
            case let source? where facts.pixelWidth > 0 && facts.pixelHeight > 0:
                Picture(source: source, size: isTurned ? SIMD2(facts.pixelHeight, facts.pixelWidth) : SIMD2(facts.pixelWidth, facts.pixelHeight))
            case .some, nil: throw Self.unreadable(name)
            }
        }
    }

    private static func drawn(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { source in CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) }
    }

    private static func unreadable(_ name: String) -> RenderingError { .refused(RenderingError.Refusal(.malformed, stating: "\(name) cannot be read as a picture")) }

    // --- [UNPACKING]

    private func unpackedName(_ name: String) -> String {
        let parts = name.split { letter in "/\\:".contains(letter) || letter.isNewline || letter == "\0" }.filter { part in part != "." && part != ".." }
        return String("\(title)_\(parts.joined(separator: "_"))".suffix(200))
    }

    func unpack(_ names: some Sequence<String>) throws(RenderingError) {
        let files = try unpacked.map { folder throws(RenderingError) in
            try names.map { name throws(RenderingError) -> (url: URL, data: Data)? in
                switch try content(name) {
                case .bytes(let data)?: (folder.appending(component: unpackedName(name)), data)
                case .file, nil: nil
                }
            }.compactMap(\.self)
        }
        let missing = files?.filter { url, data in (try? Data(contentsOf: url, options: .mappedIfSafe)) != data } ?? []
        _ = try missing.map { url, data throws(RenderingError) in
            let taken = RenderingError.refused(RenderingError.Refusal(.repeated, stating: "\(url.lastPathComponent) cannot be written over another file of that name"))
            try RenderingError.bridging(as: { error in error.code == CocoaError.fileWriteFileExists.rawValue ? taken : .unwritten(error) }) { try data.write(to: url, options: .withoutOverwriting) }
        }
    }
}

extension String {
    var isPicture: Bool { UTType(filenameExtension: URL(filePath: self).pathExtension)?.conforms(to: .image) == true }
    var fileType: String { URL(filePath: self).pathExtension.lowercased() }
}

// --- [ARCHIVES] ------------------------------------------------------------------------

private struct Archive: Sendable {
    private struct Entry {
        let flags: Int
        let method: Int
        let packed: Int
        let size: Int
        let start: Int
    }

    private let data: Data
    private let title: String
    private let entries: OrderedDictionary<String, Entry>

    var names: [String] { entries.keys.elements }

    init(contentsOf url: URL) throws(RenderingError) {
        let data = try RenderingError.bridging(as: { _ in .unreadable(url, as: "an archive") }) { try Data(contentsOf: url, options: .mappedIfSafe) }
        let tail = data.suffix(1 << 16 + 22)
        let end = tail.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards).map { found in found.lowerBound - data.startIndex }
        let first = end.flatMap { end in data.word(end + 16) }
        let rows = sequence(state: first ?? data.count) { place -> (name: String, entry: Entry)? in
            let (row, title) = (place, data.half(place + 28) ?? 0)
            place += 46 + title + (data.half(row + 30) ?? 0) + (data.half(row + 32) ?? 0)
            let entry = Entry(
                flags: data.half(row + 8) ?? 0, method: data.half(row + 10) ?? 0, packed: data.word(row + 20) ?? 0, size: data.word(row + 24) ?? 0, start: data.word(row + 42) ?? 0)
            return data.word(row) == 0x0201_4B50 ? (String(decoding: data.dropFirst(row + 46).prefix(title), as: UTF8.self), entry) : nil
        }
        (self.data, title) = (data, url.lastPathComponent)
        entries = OrderedDictionary(rows.filter { row in !row.name.hasSuffix("/") }.map { row in (row.name, row.entry) }) { first, _ in first }
        switch (end, first) {
        case (nil, _), (_, nil): throw refusal(.malformed, "is no archive")
        case (_, let first?) where first == Int(UInt32.max): throw refusal(.unsupported, "is an archive of more than 4 GB, which is not read here")
        case (_, _): ()
        }
    }

    func holds(_ name: String) -> Bool { entries[name] != nil }

    func data(_ name: String, within memory: PixelBudget = .memory) throws(RenderingError) -> Data {
        let entry = entries[name]
        let start = entry.flatMap { entry in
            data.word(entry.start) == 0x0403_4B50 ? data.half(entry.start + 26).flatMap { title in data.half(entry.start + 28).map { extra in entry.start + 30 + title + extra } } : nil
        }
        switch (entry, start) {
        case (let entry?, _) where entry.flags & 1 == 1: throw refusal(.unsupported, "keeps \(name) under a password")
        case (let entry?, _) where entry.size > memory.bytes: throw refusal(.outside(0...Double(memory.bytes)), "holds \(name) of \(entry.size.formatted(.byteCount(style: .memory))), more than memory takes")
        case (let entry?, let start?) where start + entry.packed <= data.count:
            let packed = data.dropFirst(start).prefix(entry.packed)
            switch entry.method == 0 ? Data(packed) : entry.method == 8 ? packed.inflated(to: entry.size) : nil {
            case let whole?: return whole
            case nil: throw refusal(.malformed, "holds \(name) damaged, longer than it states or packed in a way not read here")
            }
        case (_, _): throw refusal(.malformed, "ends before \(name) does")
        }
    }

    private func refusal(_ reason: RenderingError.Refusal.Reason, _ statement: String) -> RenderingError { .refused(RenderingError.Refusal(reason, stating: "\(title) \(statement)")) }
}

extension Data {
    private func number<Number: FixedWidthInteger & BitwiseCopyable>(_ place: Int, _: Number.Type) -> Int? {
        place >= 0 && place + MemoryLayout<Number>.size <= count ? Int(truncatingIfNeeded: unsafe withUnsafeBytes { bytes in unsafe Number(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: Number.self)) }) : nil
    }

    fileprivate func half(_ place: Int) -> Int? { number(place, UInt16.self) }
    func word(_ place: Int) -> Int? { number(place, UInt32.self) }

    fileprivate func inflated(to size: Int) -> Data? {
        var whole = [UInt8](repeating: 0, count: size + 1)
        let filled = unsafe compression_decode_buffer(&whole, size + 1, [UInt8](self), count, nil, COMPRESSION_ZLIB)
        return filled == size ? Data(whole.prefix(size)) : nil
    }
}
