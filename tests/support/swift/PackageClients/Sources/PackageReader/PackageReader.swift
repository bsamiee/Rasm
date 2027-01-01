internal import CoatLayout
internal import Coatings
internal import Foundation
internal import MeshDigest
internal import Surface

#if HAS_RENDERING
    internal import Effects
    internal import Halos
    internal import Materials
    internal import MaterialsLayout
    internal import Rendering
    internal import SchedulingLayout
    internal import SurfaceDigest
    internal import SurfaceDigests
    internal import VectorLayout
#endif

// --- [TYPES] ---------------------------------------------------------------------------

private struct Coat: Encodable {
    let name: String
    let size: Double
    let tint: [Float]

    init(_ name: String, _ coat: studio_coat) {
        self.name = name
        size = Double(coat.grain.size)
        tint = [coat.tint.x, coat.tint.y, coat.tint.z, coat.tint.w].map(Float.init)
    }
}

#if HAS_RENDERING
    private struct Control: Encodable {
        let name: String
        let unit: String
        let limits: [Double]
        let usual: [Double]

        init(_ parameter: RecordParameter) {
            name = parameter.name
            unit = parameter.symbol
            limits = [parameter.limits.lowerBound, parameter.limits.upperBound]
            usual = [parameter.usual.lowerBound, parameter.usual.upperBound]
        }
    }

    private struct Look: Codable { let effects: EffectChain }

    private struct Refusal: Encodable {
        let reason: String
        let place: String?
        let value: Double?

        init(_ refusal: RenderingError.Refusal) {
            reason = refusal.reason.description
            place = refusal.place
            value = refusal.value
        }
    }
#endif

private struct Reading: Encodable {
    let frame = frameSize
    let body = bodySize
    let meshes = String(meshDigest, radix: 16)
    let lime = Coat("lime", limeCoat)
    let presets = studio_coat.presets.map { preset in Coat(preset.name, preset.value) }

    #if HAS_RENDERING
        let parameters = Array(studio_coat.parameters.keys)
        let millimeters: [Double?]
        let grain = studio_coat.parameter(\.grain.size).map(Control.init)
        let aggregate = studio_coat.parameter(\.grain) != nil

        let mesh = meshSize
        let reach = reachSize
        let denoising = String(denoisingDigest, radix: 16)
        let selected = [digests.meshes, digests.denoising].map { String($0, radix: 16) }

        let glyphSize = MemoryLayout<vector_glyph>.size
        let glyphAlignment = MemoryLayout<vector_glyph>.alignment
        let outline = MemoryLayout<vector_glyph>.offset(of: \.outline)

        let duration = unsafe scheduling_commands.parameter(\.longest).map(Control.init)
        let seconds = unsafe scheduling_commands.parameter(\.seconds) != nil
        let held = [0.0, 0.5, 1.25].map { value in unsafe scheduling_commands.held(value, at: \.longest) }
        let refusals = unsafe scheduling_commands.refusals(of: 1.25, at: \.longest).map(Refusal.init)

        let distance = material_view.parameter(\.distance).map { field in [field.usual.lowerBound, field.usual.upperBound] }
        let camera: [Float]
        let preservedView: Bool

        let design: String
        let computed: Refusal?
        let preservedHalo: Bool
        let preservedImageHalo: Bool
        let openedWithoutCatalog: Bool
        let unregistered: String

        init() throws(any Error) {
            do throws(RenderingError) {
                _ = try RecordStorage<Ring>(fields: [.init("diameter", \.diameter), .init("color", \.color)])
                computed = nil
            } catch { computed = error.refusal.map(Refusal.init) }

            var changed = studio_coat.lime
            changed.grain.size = 0.00075
            millimeters = [grainSizeInMillimeters(), grainSizeInMillimeters(changed)]

            let view = try JSONDecoder().decode(material_view.self, from: JSONEncoder().encode(material_view.grazing))
            camera = [view.toward.x, view.toward.y, view.toward.z, view.up.x, view.up.y, view.up.z, view.distance, view.share]
            preservedView = view == .grazing

            let catalog: DesignCatalog = ["halo": Halo.self]
            let halo = try Halo(radius: 7.5)
            let original = try Design(Look(effects: EffectChain { halo }), knowing: catalog)
            var replacement = halo
            replacement.color = .black
            design = try original.setting("effects", to: EffectChain { replacement }, knowing: catalog).text
            let saved = try Design(design)
            let expected = [try Halo(radius: halo.radius, color: .black)]
            func preservesHalo(_ group: some EffectGroup) -> Bool { (group.parts as? [Halo]) == expected && group.authoredColors == [.black] }
            preservedHalo = try preservesHalo(saved.value(Look.self, knowing: catalog).effects)
            preservedImageHalo = try preservesHalo(saved.value(ImageEffectChain.self, at: "effects", knowing: catalog))
            let unknown = try saved.value(Look.self)
            openedWithoutCatalog = unknown.effects.parts.first is Halo
            unregistered = try Design(unknown).text
        }
    #else
        let listing = studio_coat.listing
    #endif
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct PackageReader { static func main() throws(any Error) { print(String(decoding: try JSONEncoder().encode(Reading()), as: UTF8.self)) } }
