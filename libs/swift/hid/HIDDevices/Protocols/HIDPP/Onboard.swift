internal import Algorithms
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Onboard: FeatureReading {
        static let revisingFunctions: Set<UInt8> = [1, 3, 6, 7, 8, 0x0C]

        public enum Mode: UInt8, CaseIterable, Codable, Sendable {
            case onboard = 1
            case host = 2
        }

        public enum Change: Sendable {
            case mode(Mode)
            case profile(UInt8)
        }

        public struct Entry: Equatable, Sendable {
            public let sector: UInt16
            public let status: UInt8
            public let reserved: UInt8

            public var isEnabled: Bool { status != 0 }
            public var index: UInt8? { sector & 0xFF == 0 ? nil : UInt8(truncatingIfNeeded: sector) }
            fileprivate var selectableIndex: UInt8? { isEnabled && sector <= UInt8.max ? index : nil }
        }

        public let reading: Reading
        public let modeByte: UInt8
        public let rawSelection: Data
        public let entries: Result<[Entry], DeviceError>
        public let isFactory: Bool
        let revision: Int

        public var memoryModel: UInt8 { reading[0] }
        public var profileFormat: UInt8 { reading[1] }
        public var macroFormat: UInt8 { reading[2] }
        public var profileCount: UInt8 { reading[3] }
        public var factoryCount: UInt8 { reading[4] }
        public var buttonCount: UInt8 { reading[5] }
        public var sectorCount: UInt8 { reading[6] }
        public var sectorSize: UInt16 { reading.word(7) }
        public var mechanicalLayout: UInt8 { reading[9] }
        public var mode: Mode? { Mode(rawValue: modeByte) }
        public var index: UInt8? { rawSelection.first == 0 ? rawSelection.dropFirst().first.flatMap { code in entries.success.flatMap { rows in Self.entry(code, in: rows) }?.index } : nil }

        public var selectableProfiles: [UInt8] {
            switch entries {
            case .success(let rows) where mode == .onboard && !isFactory: rows.grouped(by: \.index).values.compactMap { $0.count == 1 ? $0.first?.selectableIndex : nil }.sorted()
            case .success, .failure: []
            }
        }

        public var profileChoices: (selected: UInt8?, slots: [UInt8]) {
            let selected = mode == .onboard ? index : nil
            return (selected, Set(selectableProfiles + [selected].compacted()).sorted())
        }

        public func matches(_ change: Change) throws(DeviceError) -> Bool {
            switch change {
            case .mode(let expected): return mode == expected
            case .profile(let slot):
                _ = try entries.get()
                return mode == .onboard && !isFactory && index == slot
            }
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.onboard() }

        fileprivate func selection(_ index: UInt8) throws(DeviceError) -> Entry { try DeviceError.require(Self.entry(index, in: try entries.get()), or: .unsupportedRoute) }

        private static func entry(_ index: UInt8, in rows: [Entry]) -> Entry? {
            let candidates = rows.lazy.filter { $0.index == index }.prefix(2)
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    public struct DPIIndex: FeatureReading {
        public let reading: Reading
        let revision: Int

        public var index: UInt8 { reading[0] }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.dpiIndex() }
    }

    public struct Profile: HIDConnection.Observation {
        public enum Assignment: Equatable, Sendable {
            case mouse(UInt16)
            case keyboard(modifiers: UInt8, key: UInt8)
            case consumer(UInt16)

            fileprivate var bytes: [UInt8] {
                switch self {
                case .mouse(let buttons): [0x80, 1] + buttons.bytes(.bigEndian)
                case .keyboard(let modifiers, let key): [0x80, 2, modifiers, key]
                case .consumer(let usage): [0x80, 3] + usage.bytes(.bigEndian)
                }
            }
        }

        public enum Change: Equatable, Sendable {
            case reportInterval(UInt8)
            case defaultDPIIndex(UInt8)
            case shiftedDPIIndex(UInt8)
            case resolution(index: UInt8, dpi: UInt16)
            case name(String)
            case button(index: UInt8, shifted: Bool, assignment: Assignment)
        }

        public enum Issue: Equatable, Sendable {
            case conflict(Int, Int)
            case unsupported(Int)
            case invalid(Int)
            case image(slot: UInt8)
        }

        public let onboard: Onboard
        public let index: UInt8
        public let sector: UInt16
        public let image: Data
        public let unit: Identity.Unit?
        public let receivedAt: ContinuousClock.Instant

        public var isFactory: Bool { onboard.isFactory }
        public var target: HIDConnection.Target { onboard.target }
        public var hasValidChecksum: Bool { image.count >= 2 && image.bytes.load(fromByteOffset: image.count - 2, as: UInt16.self, .bigEndian) == Self.checksum(image.dropLast(2)) }

        fileprivate var isWritable: Bool {
            onboard.memoryModel == 1 && (1...5).contains(onboard.profileFormat) && onboard.macroFormat == 1 && !isFactory && sector != 0 && sector < UInt16(onboard.sectorCount)
                && image.count == Int(onboard.sectorSize) && image.count >= 15 && hasValidChecksum
        }

        public func fit(_ changes: [Change]) -> [Issue] { patch(changes).issues }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.profile(index) }

        static func checksum(_ bytes: Data) -> UInt16 { bytes.reduce(UInt16.max) { crc, byte in (0..<8).reduce(crc ^ UInt16(byte) << 8) { crc, _ in crc << 1 ^ (crc & 0x8000 == 0 ? 0 : 0x1021) } } }

        fileprivate func patch(_ changes: [Change]) -> (bytes: Data, issues: [Issue]) {
            let places = changes.map(place)
            let limit = image.count - 2
            let supported = places.indices.lazy.filter { places[$0].isValid && places[$0].isSupported && places[$0].offset + places[$0].bytes.count <= limit }
            let owners = Dictionary(supported.map { (places[$0].offset, $0) }, uniquingKeysWith: { first, _ in first })
            let verdicts = places.enumerated().compactMap { ordinal, place -> Issue? in
                switch owners[place.offset] {
                case _ where !place.isValid: .invalid(ordinal)
                case let owner? where place.isSupported: places[owner].bytes == place.bytes ? nil : .conflict(owner, ordinal)
                default: .unsupported(ordinal)
                }
            }
            var edited = image
            owners.values.forEach { ordinal in
                let place = places[ordinal]
                edited.replaceSubrange(place.offset..<(place.offset + place.bytes.count), with: place.bytes)
            }
            let unresolved = [owners[1], owners[2]].compactMap(\.self).filter { ordinal in
                let offset = 3 + Int(places[ordinal].bytes[0]) * 2
                return offset + 2 > limit || edited.bytes.load(fromByteOffset: offset, as: UInt16.self) == 0
            }
            let issues = isWritable ? verdicts + unresolved.map(Issue.invalid) : [.image(slot: index)]
            let payload = edited.dropLast(2)
            return (issues.isEmpty ? payload + Self.checksum(payload).bytes(.bigEndian) : image, issues)
        }

        private func place(_ change: Change) -> (offset: Int, bytes: [UInt8], isValid: Bool, isSupported: Bool) {
            switch change {
            case .reportInterval(let interval): (0, [interval], (1...8).contains(interval), true)
            case .defaultDPIIndex(let index): (1, [index], index < 5, true)
            case .shiftedDPIIndex(let index): (2, [index], index < 5, onboard.mechanicalLayout >> 2 & 3 == 2)
            case .resolution(let index, let dpi): (3 + Int(index) * 2, dpi.bytes(.littleEndian), index < 5 && dpi != 0, true)
            case .name(let name):
                (
                    160, name.utf16.prefix(24).flatMap { unit in unit.bytes(.littleEndian) }.padded(to: 48), onboard.profileFormat < 2 || name.utf16.count <= 24 && !name.utf16.contains(0),
                    onboard.profileFormat >= 2
                )
            case .button(let index, let shifted, let assignment):
                ((shifted ? 96 : 32) + Int(index) * 4, assignment.bytes, true, index < min(16, onboard.buttonCount) && (!shifted || onboard.mechanicalLayout & 3 == 2))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP {
    public static let onboardProfiles = Query<Onboard> { transaction async throws(DeviceError) in try await transaction.onboard() }

    public static let onboardSelection = Setting<Onboard, Onboard.Change> { state, change throws(DeviceError) in
        let plan: @Sendable (Onboard) throws(DeviceError) -> [HIDConnection.Step]
        switch change {
        case .mode(let mode):
            plan = { live throws(DeviceError) in try live.difference(mode.rawValue, expecting: state) { $0.modeByte }.map { [live.reading.feature.write(1, [$0], fields: [.mode])] } ?? [] }
        case .profile(let index):
            let entry = try state.selection(index)
            try DeviceError.require(!state.isFactory && entry.selectableIndex == index, .unsupportedReport)
            try DeviceError.require(state.mode == .onboard, .unsupportedRoute)
            plan = { live throws(DeviceError) in
                let current = try live.selection(index)
                let unchanged = state.rawSelection == live.rawSelection && state.mode == live.mode
                try DeviceError.require(unchanged && !live.isFactory && current == entry, .conflict)
                return live.index == index ? [] : [live.reading.feature.write(3, [0, index, 0], fields: [.profile])]
            }
        }
        return { live, _ throws(DeviceError) in
            try DeviceError.require(live.revision == state.revision, .conflict)
            return try plan(live)
        }
    }

    public static let dpiIndex = Query<DPIIndex> { transaction async throws(DeviceError) in try await transaction.dpiIndex() }

    public static let dpiSelection = Setting<DPIIndex, UInt8> { state, index throws(DeviceError) in
        try DeviceError.require(index < 5, .unsupportedReport)
        return { live, _ throws(DeviceError) in
            try DeviceError.require(live.revision == state.revision, .conflict)
            return try live.difference(index, expecting: state) { $0.index }.map { [live.reading.feature.write(0x0C, [$0], fields: [.dpiIndex])] } ?? []
        }
    }

    public static func profile(at index: UInt8) -> Query<Profile> { Query { transaction async throws(DeviceError) in try await transaction.profile(index) } }

    public static let profileImage = Setting<Profile, [Profile.Change]> { profile, changes throws(DeviceError) in
        let patch = profile.patch(changes)
        try DeviceError.require(patch.issues.isEmpty, .profile(patch.issues))
        try DeviceError.require(profile.unit != nil && profile.onboard.mode == .onboard, .unsupportedRoute)
        return { live, _ throws(DeviceError) in
            let (feature, entries, known) = (live.onboard.reading.feature, try live.onboard.entries.get(), try profile.onboard.entries.get())
            let isSame = live.onboard.mode == .onboard && live.sector == profile.sector && live.image == profile.image && live.onboard.reading.parameters == profile.onboard.reading.parameters
            try DeviceError.require(live.unit == profile.unit && live.onboard.revision == profile.onboard.revision, .staleTarget)
            try DeviceError.require(isSame && entries == known && entries.count(where: { $0.sector == live.sector }) == 1, .conflict)
            func write(_ function: UInt8, _ arguments: [UInt8] = []) -> HIDConnection.Step { feature.write(function, arguments, fields: [.profileData], storage: .sector(live.sector)) }
            let start = write(6, live.sector.bytes(.bigEndian) + [0, 0] + live.onboard.sectorSize.bytes(.bigEndian))
            let blocks = patch.bytes.chunks(ofCount: Frame.long.capacity).map { write(7, $0.padded(to: Frame.long.capacity)) }
            return live.image == patch.bytes ? [] : [start] + blocks + [write(8)]
        }
    }
}

extension HIDConnection.Edit where Value == HIDPP.Onboard, Request == HIDPP.Onboard.Change {
    public var selection: (state: Value?, failure: DeviceError?) {
        switch self {
        case .unchanged(let value): return (value, nil)
        case .attempted(_, let change, _, let stopped, let result):
            let matches = Result { () throws(DeviceError) in try result.get().matches(change) }
            let failure = matches.failure?.adding([stopped]) ?? stopped ?? (matches.success == true ? nil : DeviceError.conflict)
            return (result.success, failure)
        }
    }
}

extension HIDConnection.Edit where Value == HIDPP.Profile, Request == [HIDPP.Profile.Change] {
    public var matchesRequestedImage: Bool? {
        switch self {
        case .unchanged: true
        case .attempted(_, _, _, _, .failure): nil
        case .attempted(let prior, let changes, _, _, .success(let observed)):
            prior.unit == observed.unit && prior.sector == observed.sector && prior.target == observed.target && prior.patch(changes).bytes == observed.image
        }
    }
}

extension HIDConnection.Transaction {
    fileprivate func onboard() async throws(DeviceError) -> HIDPP.Onboard {
        let info = try await query(.onboardProfiles, minimum: .long)
        let mode = try await query(info.feature, 2)[0]
        let selection = try await query(info.feature, 4).parameters
        let user = await Result { () async throws(DeviceError) in try await entries(in: 0, count: info[3], of: info) }
        let isFactory = user.success?.isEmpty == true && info[4] > 0
        let factory = await outcome(when: isFactory) { () async throws(DeviceError) in try await entries(in: 0x0100, count: info[4], of: info) }
        return HIDPP.Onboard(
            reading: info, modeByte: mode, rawSelection: selection, entries: factory ?? user, isFactory: isFactory && factory?.failure == nil, revision: try directory(target) { $0.profileRevision })
    }

    fileprivate func dpiIndex() async throws(DeviceError) -> HIDPP.DPIIndex { HIDPP.DPIIndex(reading: try await query(.onboardProfiles, 0x0B), revision: try directory(target) { $0.profileRevision }) }

    fileprivate func profile(_ index: UInt8) async throws(DeviceError) -> HIDPP.Profile {
        let state = try await onboard()
        let sector = try state.selection(index).sector
        let unit = try await unit(target)
        let image = try await bytes(count: Int(state.sectorSize)) { read async throws(DeviceError) in try await block(after: read, of: sector, in: state.reading) }
        let profile = HIDPP.Profile(onboard: state, index: index, sector: sector, image: image, unit: unit, receivedAt: connection.watch.now())
        try DeviceError.require(profile.hasValidChecksum, .profile([.image(slot: index)]))
        return profile
    }

    private func entries(in sector: UInt16, count: UInt8, of info: HIDPP.Reading) async throws(DeviceError) -> [HIDPP.Onboard.Entry] {
        func ends(_ row: Data) -> Bool { row.bytes.load(fromByteOffset: 0, as: UInt16.self) == .max }
        let directory = try await bytes(count: min(Int(count), max(Int(info.word(7)) - 2, 0) / 4) * 4) { read async throws(DeviceError) in
            read.suffix(HIDPP.Frame.long.capacity).chunks(ofCount: 4).contains(where: ends) ? Data() : try await block(after: read, of: sector, in: info)
        }
        return directory.chunks(ofCount: 4).prefix { !ends($0) }.map { entry in
            let bytes = entry.bytes
            return HIDPP.Onboard.Entry(sector: bytes.load(fromByteOffset: 0, as: UInt16.self, .bigEndian), status: bytes[2], reserved: bytes[3])
        }
    }

    private func block(after read: Data, of sector: UInt16, in info: HIDPP.Reading) async throws(DeviceError) -> Data {
        let (size, capacity) = (Int(info.word(7)), HIDPP.Frame.long.capacity)
        try DeviceError.require(size >= capacity, .unsupportedReport)
        let offset = min(read.count, size - capacity)
        let block = try await query(info.feature, 5, (sector.bytes(.bigEndian) + UInt16(offset).bytes(.bigEndian)).padded(to: capacity), minimum: .long).parameters
        try DeviceError.require(block.starts(with: read.dropFirst(offset)), .conflict)
        return block.dropFirst(read.count - offset)
    }
}
