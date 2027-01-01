internal import Algorithms
internal import Concurrency
internal import Encoding
internal import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Observation
public import OrderedCollections
public import ParametersLayout
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class Studio: Observable, Sendable {
    @MemberwiseInit(.public) public struct Map: Sendable {
        public enum Source: Sendable {
            case backdrop(shading_light_studio)
            case panorama(any MTLTexture)
            case radiance(any MTLTexture)
        }

        @Init(label: "_") public var source: Source = .backdrop(.photographic)
        public var turn: packed_quaternion = .zero
        public var gain: SIMD3<Float> = .one

        fileprivate func record(on device: any MTLDevice, at place: String) throws(RenderingError) -> material_surroundings {
            func sampled(_ texture: any MTLTexture) throws(RenderingError) -> Unmanaged<any MTLTexture> {
                try texture.requireSampling(on: device, at: place)
                return unsafe .passUnretained(texture)
            }
            var record = unsafe material_surroundings()
            unsafe (record.turn, record.gain, record.enabled) = (turn, packed_float3(gain), 1)
            switch source {
            case .backdrop(let backdrop): unsafe record.backdrop = backdrop
            case .panorama(let map): unsafe record.panorama = try sampled(map)
            case .radiance(let map): unsafe record.radiance = try sampled(map)
            }
            return unsafe record
        }
    }

    @MemberwiseInit(.public) public struct Surroundings: Sendable {
        public var illumination: Map = Map()
        public var reflection: Map? = nil
        public var background: Map? = nil
        public var sun: Float = 0
        public var masks: [LightMask] = []
        public var size: Float = 0
        public var side: UInt32 = 0
        public var filteredSide: UInt32 = 0
    }

    public struct Environment: Sendable {
        public let record: shading_light_environment
        public let sun: shading_light
        public let radiance: any MTLTexture
        public let filtered: any MTLTexture
    }

    public struct Sources: Sendable {
        public let revision: UInt64
        public let lamps: [SceneLamp]
        public let surroundings: Surroundings
        private let maps: Environment?

        @unsafe fileprivate init(_ rig: Rig, revision: UInt64, from lighting: material_lighting, by runtime: material_interface) {
            let stated = unsafe runtime.lighting_sources_read(lighting)
            var surroundings = rig.surroundings
            unsafe (surroundings.side, surroundings.filteredSide) = (stated.side, stated.filtered_side)
            (self.revision, self.surroundings, lamps) = (revision, surroundings, rig.lamps)
            var radiance: (any MTLTexture)?
            var filtered: (any MTLTexture)?
            var sun = shading_light()
            let record = unsafe runtime.lighting_environment_read(lighting, &radiance, &filtered, &sun)
            maps =
                switch (radiance, filtered) {
                case (let radiance?, let filtered?): Environment(record: record, sun: sun, radiance: radiance, filtered: filtered)
                case (nil, _), (_, nil): nil
                }
        }

        public var environment: Environment { get throws(RenderingError) { try RenderingError.require(maps, or: .unmet(.requiredInput)) } }
    }

    fileprivate struct Rig: Sendable {
        var lamps: [SceneLamp]
        var surroundings: Surroundings

        init(_ placed: PlacedRig) { self.init(placed.lamps, in: Surroundings(illumination: Map(.backdrop(placed.surroundings)), masks: placed.masks)) }
        init(_ lamps: [SceneLamp], in surroundings: Surroundings) { (self.lamps, self.surroundings) = (lamps, surroundings) }

        func resolved(in library: MaterialLibrary) async throws(RenderingError) -> Self {
            try RenderingError.checkCancellation()
            @Sendable func opened(_ picture: FieldPicture?, at place: String) async throws(RenderingError) -> FieldPicture? {
                switch (picture, picture?.source) {
                case (nil, _), (_, .texture?): return picture
                case (let picture?, _):
                    return try await RenderingError.placed(at: place) { () async throws(RenderingError) in
                        try await .texture(library.requiredPictures.texture(of: MaterialPicture(picture)), holds: picture.holds)
                    }
                }
            }
            var rig = self
            func bare(_ lamp: SceneLamp) -> Bool { lamp.picture == nil && lamp.profile == nil }
            rig.lamps =
                lamps.allSatisfy(bare)
                ? lamps
                : try await lamps.enumerated().concurrentMap(
                    reusing: { _, lamp in bare(lamp) ? lamp : nil },
                    { index, stated async throws(RenderingError) in
                        var lamp = stated
                        lamp.picture = try await opened(stated.picture, at: "lights[\(index)].picture")
                        lamp.profile = try await opened(stated.profile?.holding(.data), at: "lights[\(index)].profile")
                        return lamp
                    })
            let masks = surroundings.masks
            rig.surroundings.masks =
                masks.allSatisfy { $0.picture == nil }
                ? masks
                : try await masks.enumerated().concurrentMap(
                    reusing: { _, mask in mask.picture == nil ? mask : nil },
                    { index, stated async throws(RenderingError) in
                        var mask = stated
                        mask.picture = try await opened(stated.picture, at: "masks[\(index)].picture")
                        return mask
                    })
            try RenderingError.checkCancellation()
            return rig
        }

        @safe func lent<Value>(to device: any MTLDevice, _ body: (UnsafePointer<material_light_sources>) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
            defer { extendLifetime(self) }
            func handle(_ picture: FieldPicture?, at place: String) throws(RenderingError) -> UInt64 {
                switch picture?.source {
                case .texture(let texture)?:
                    try texture.requireSampling(on: device, at: place)
                    return unsafe UInt64(UInt(bitPattern: Unmanaged.passUnretained(texture).toOpaque()))
                case .content?, .file?, .image?, .made?: throw .refused(.init(.unfit, at: place, stating: "\(place) needs its texture before the studio opens"))
                case nil: return 0
                }
            }
            let numbers = lamps.lazy.reductions(UInt32(0)) { count, lamp in lamp.emitter == nil ? count : count + 1 }.dropFirst()
            let lights = try zip(lamps, numbers).enumerated().map { entry throws(RenderingError) in
                let (place, (lamp, number)) = ("lights[\(entry.offset)]", entry.element)
                try lamp.requirePortable(at: place)
                try RenderingError.require(lamp.masks.isEmpty, .invalid, at: "\(place).masks", stating: "A studio applies one ordered mask list to every lamp")
                var row = lamp.record
                (row.picture.handle, row.profile.handle) = try (handle(lamp.picture, at: "\(place).picture"), handle(lamp.profile, at: "\(place).profile"))
                row.emitter = lamp.emitter == nil ? 0 : number
                return row
            }
            let masks = try surroundings.masks.enumerated().map { index, mask throws(RenderingError) in
                let place = "masks[\(index)]"
                try mask.requirePortable(at: place)
                var row = mask.record
                row.picture.handle = try handle(mask.picture, at: "\(place).picture")
                return row
            }
            let emitters = lamps.compactMap(\.emitter)
            let illumination = try unsafe surroundings.illumination.record(on: device, at: "illumination")
            var rig = unsafe material_light_sources()
            unsafe (rig.panorama, rig.radiance, rig.backdrop, rig.turn, rig.gain) = (illumination.panorama, illumination.radiance, illumination.backdrop, illumination.turn, illumination.gain)
            unsafe rig.reflection = try surroundings.reflection?.record(on: device, at: "reflection") ?? .init()
            unsafe rig.background = try surroundings.background?.record(on: device, at: "background") ?? .init()
            unsafe (rig.sun, rig.size, rig.side, rig.filtered_side) = (surroundings.sun, surroundings.size, surroundings.side, surroundings.filteredSide)
            return try lights.withUnsafeBufferPointer { lights throws(RenderingError) in
                try masks.withUnsafeBufferPointer { masks throws(RenderingError) in
                    try emitters.withUnsafeBufferPointer { emitters throws(RenderingError) in
                        unsafe (rig.lights.first, rig.lights.count) = try (lights.baseAddress, UInt32(whole: lights.count, at: "lights"))
                        unsafe (rig.masks.first, rig.masks.count) = try (masks.baseAddress, UInt32(whole: masks.count, at: "masks"))
                        unsafe (rig.emitters.first, rig.emitters.count) = try (emitters.baseAddress, UInt32(whole: emitters.count, at: "emitters"))
                        return try withUnsafePointer(to: rig, body)
                    }
                }
            }
        }
    }

    let library: MaterialLibrary
    let handle: material_lighting
    let turns = AsyncLock()
    private let edits = AsyncLock()
    private let registrar = ObservationRegistrar()
    private let state: Mutex<Sources>

    private init(_ rig: Rig, in library: MaterialLibrary) throws(RenderingError) {
        let lighting = try rig.lent(to: library.requiredDevice) { record throws(RenderingError) in
            try unsafe library.made { lighting, error in unsafe library.runtime.lighting_create(library.handle, record, lighting, error) }
        }
        unsafe (self.library, handle) = (library, lighting)
        state = unsafe Mutex(Sources(rig, revision: 0, from: lighting, by: library.runtime))
    }

    public convenience init(in library: MaterialLibrary) throws(RenderingError) {
        switch library.rigs.values.first {
        case let preset?: try self.init(preset, in: library)
        case nil:
            var room = unsafe shading_light_rig()
            unsafe room.room = .photographic
            try unsafe self.init(room, in: library)
        }
    }

    public convenience init(_ preset: MaterialLibrary.Preset, in library: MaterialLibrary) throws(RenderingError) {
        try library.require(preset, stage: String(describing: shading_light_rig.self))
        try unsafe self.init(preset.bytes.unsafeLoadUnaligned(as: shading_light_rig.self), in: library)
    }

    @unsafe public convenience init(_ rig: shading_light_rig, in library: MaterialLibrary) throws(RenderingError) { try self.init(Rig(unsafe rig.placed()), in: library) }

    public convenience init(_ sky: (radiance: any MTLTexture, lamps: [shading_light]), library: MaterialLibrary) throws(RenderingError) {
        try self.init(Rig(sky.lamps.map { light in SceneLamp(light) }, in: Surroundings(illumination: Map(.radiance(sky.radiance)))), in: library)
    }

    @concurrent public convenience init(_ lamps: [SceneLamp], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) async throws(RenderingError) {
        try await self.init(Rig(lamps, in: surroundings).resolved(in: library), in: library)
    }

    @concurrent public convenience init(_ lamps: [shading_light], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) async throws(RenderingError) {
        try await self.init(lamps.map { light in SceneLamp(light) }, in: surroundings, library: library)
    }

    deinit {
        unsafe library.runtime.lighting_destroy(handle)
        extendLifetime(library)
    }

    private func observed<Value: Sendable>(_ path: KeyPath<Sources, Value>) -> Value {
        registrar.access(self, keyPath: \.revision)
        return state.withLock { held in held[keyPath: path] }
    }

    public var sources: Sources { observed(\.self) }
    public var revision: UInt64 { observed(\.revision) }
    public var lamps: [SceneLamp] { observed(\.lamps) }
    public var environment: Environment { get throws(RenderingError) { try sources.environment } }

    @concurrent public func edit(_ lamps: [SceneLamp], in surroundings: Surroundings = Surroundings()) async throws(RenderingError) {
        let prior = try await edits.withLock { () async throws(RenderingError) in
            let rig = try await Rig(lamps, in: surroundings).resolved(in: library)
            return try await turns.withLock { () async throws(RenderingError) in
                try rig.lent(to: library.requiredDevice) { record throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    try unsafe library.settled { error in unsafe library.runtime.lighting_edit(handle, record, error) }
                }
                let next = unsafe Sources(rig, revision: state.withLock(\.revision) + 1, from: handle, by: library.runtime)
                return registrar.withMutation(of: self, keyPath: \.revision) { state.withLock { held in exchange(&held, with: next) } }
            }
        }
        extendLifetime(prior)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary { public var rigs: OrderedDictionary<String, Preset> { stages[String(describing: shading_light_rig.self)]?.presets ?? [:] } }
