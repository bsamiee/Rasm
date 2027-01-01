# [DESIGNS]

Keep a chain of effects as a document, change it, send it and draw it again.

## [01]-[POSTER]

`Design` holds a JSON object. Give the object a title and an `EffectChain` to save a poster. The catalog maps each effect's type to its name in the document.

In this poster a painted mask controls the grade, glare dirt and warp. A video clip controls the density of the stars. The title and seal share a lamp. A separate package supplies `Halo`.

```swift
struct Poster: Codable {
    var title: String
    var effects: EffectChain
}

let custom: DesignCatalog = ["halo": Halo.self]

func look(painted: CGImage, clip: ClipDecoder) throws(RenderingError) -> EffectChain {
    let halo = try Halo()
    let mask = Following.picture(.image(painted, holds: .data))
    let light = Following(ClipSource(clip).reading(.picture), lane: .luminance)
    let lamp = LayerLamp(placement: .near(.sphere(radius: 6), at: .fixed(.top), height: 90), intensity: 4)
    let glass = LayerSurface(lighting: LayerLighting(lamps: [lamp]))
    return EffectChain {
        Grade([.exposure(stops: 0.4), .primary(saturation: 1.1)]).limited(to: mask)
        Glare(dirt: Varying(0.6, follows: mask))
        Warp.Turbulence(share: Varying(1, follows: mask))
        Starfield(stars: Scatter(spacing: 1.0 / 90, size: 0.0009, density: Varying(0.4, follows: light), levels: 6))
        LightShafts(position: .fixed(.top))
        EffectChain(LayerBody(outline: .rounded(), surface: glass), id: "title")
        EffectChain(LayerBody(outline: .region(effect_layer_region(CGRect(x: 40, y: 480, width: 120, height: 120), radius: 60)), surface: glass), id: "seal")
        EffectChain(NeonTube(gas: .stated(.pink)), id: "sign")
        halo
        LensFlare()
        Sharpen()
        WornFilm()
    }
}
```

Capture the drawing environment before saving colors that depend on appearance. `authoredColors` includes colors in effects and masks even when the mix is zero. Named colors such as `"pink"` and `"primary"` keep their names. The writer saves other SwiftUI colors as linear sRGB with opacity and any captured headroom.

```swift
let effects = try look(painted: painted, clip: clip)
let context = EffectContext(environment: environment, colors: effects.authoredColors)
let design = try context.withEncodingColors { try Design(Poster(title: "Night market", effects: effects), knowing: custom) }
```

Pass a string as `id` to name an effect in the document. Wrapping a decoded effect again keeps the outermost saved name. A new string ID takes precedence. This excerpt shows the named effects and their shared lamp.

```json
{
  "title": "Night market",
  "effects": [
    { "effect": "glare", "dirt": { "value": 0.6, "times": { "field": "picture" } } },
    { "effect": "layer_body", "name": "title", "surface": { "lighting": { "lamps": ["lamp"] } } },
    { "effect": "layer_body", "name": "seal", "surface": { "lighting": { "lamps": ["lamp"] } } },
    { "effect": "neon_tube", "name": "sign", "gas": "pink" }
  ],
  "fields": { "picture": { "stage": "field_picture", "picture": { "path": "poster_2.exr", "content": "data" } } },
  "lamps": { "lamp": { "intensity": 4, "placement": { "kind": "near", "shape": { "kind": "sphere", "radius": 6 }, "height": 90 } } }
}
```

A theme color names one role, as in `{ "theme": "accent" }`. A length of `12` means 12 points. The object `{ "points": 12, "share": 0.1 }` adds a tenth of the shorter side. Omit either component to use zero. An explicit null or invalid component produces a refusal at that field.

Lengths use `Double` and colors use `Float`. Ordinary fractions such as `0.1` round to the color component's precision. The reader rejects integers and higher-precision decimals that would lose information in the destination type. Headroom must be finite and at least one before rounding.

`EffectChain` and `ImageEffectChain` write their entries in drawing order. A limit on a whole chain keeps the group together. Its entry uses `"effect": "effect_chain"` or `"effect": "image_effect_chain"`, with the array of children in `_0` and the limits on the group.

Write limits and followers from the inside out. Each follower counts its inner limits in `after`. In this example the threshold follows the picture between the two limits.

```json
{
  "effect": "glare", "name": "halation",
  "limits": [{ "mix": 0.5 }, { "mix": 0.8 }],
  "following": [{ "number": "effect_glare.glare.threshold", "field": "picture", "after": 1 }]
}
```

Omit `after` for zero. Counts must be whole JSON numbers in nondecreasing order from zero through the number of limits. Two followers with the same count apply in document order. A null, quoted number, fraction or out-of-range count produces a refusal at the follower's `after` field.

### [01.1]-[EDIT]

Address a value by the keys leading to it. Select an effect by name (`effects.sign`) or index (`effects[7]`). Each edit returns a new `Design`, so you can keep earlier designs for undo.

```swift
var history = [design]

func edit(_ place: String, _ value: some Codable) throws(RenderingError) { history.append(try history[history.count - 1].setting(place, to: value, knowing: custom)) }

try edit("effects.sign.gas", EffectColor.stated(.orange))
try edit("lamps.lamp.intensity", Float(6))
history.removeLast(min(40, history.count - 1))
```

`lamps.lamp.intensity` changes both layers. `setting` also takes a whole chain at `effects`, for a view that edits the Swift value, and keeps what the document states beyond this build.

### [01.2]-[SEND]

`write` saves pictures held in memory as OpenEXR beside the document. `gatheringFiles` also copies the clips and pictures the document names into that folder.

```swift
let saved = try await history[history.count - 1].write(to: folder.appending(component: "poster.json"), gatheringFiles: true, using: queue)
```

`openingClips` opens the clips a document names. Supply the resulting catalog alongside the custom effects when reading the poster.

```swift
let received = try Design(contentsOf: url)
let clips = await received.openingClips(using: queue)
let poster = try received.value(Poster.self, knowing: custom + clips)
let reasons = poster.effects.refusals(in: EffectFrame(size: size)).map(\.description)
```

Chains and warps preserve an unknown, malformed or incompatible entry as `UnreadEffect`. Its `refusal` explains why it cannot draw. Saving writes back the original JSON value with its name, wrappers and unknown fields. Other entries still draw. Decoding a specific `Limited` or `DrivenEffect` directly throws on failure.

`SurfaceKeyframeEffect` builds each frame with a Swift closure. Sampling keeps that recipe, even when the current frame has no visible effects. Saving a chain that contains the recipe reports `unfit`. To save a still, call `shown(at:)` on the keyframe effect and store the resulting chain if all its entries support encoding.

`refusals` also identifies missing clips and numbers outside their range. Rendering clamps those numbers and keeps their authored values in the document.

Some effects draw from textures alone, such as a glyph page that follows a form or a grade in more than one draw. A view passes them through a surface, and `EffectDraw.inline(in:)` answers `.unsupported` with the reason.

### [01.3]-[FIND]

`matches` searches the title, effects, fields and choices in each design.

```swift
let found = try designs.map { url in try Design(contentsOf: url) }.filter { design in design.matches("neon market") }
```

### [01.4]-[FILM]

`ImageEffectChain` reads the same `effects` and draws them over every frame of a clip.

```swift
let shown = try received.value(ImageEffectChain.self, at: "effects", knowing: custom + clips)
try await renderer.export([ClipCut(take)], through: shown, to: film, showing: size)
```

### [01.5]-[LOOPING_NOISE]

For a four-second background, give Perlin noise a rate of change and set `Noise.period` to 4 seconds. Keep the field in place as its shape changes.

```swift
let cloud = Noise(changesPerSecond: 2, period: 4)
let background = NoiseField(noise: cloud)
```

Patterns return to their starting point at four seconds. End the clip just before that frame so the first frame plays once per loop. Zero period lets the pattern evolve without a loop. `drift` moves the field through space independently, so an arbitrary drift can leave a visible jump at the cut.

## [02]-[OWN_EFFECTS]

`Halo` comes from a package of its own that depends on the `Effects` and `Rendering` products and attaches `MetalShaderPlugin`. Its record sits at file scope under the name both Metal macros use, with a radius in points and a Display P3 color. `RecordStorage` measures the record once, as the effect is made or decoded.

```swift
public import Effects
internal import Foundation
public import Rendering

private struct HaloRecord: BitwiseCopyable, Sendable {
    let radius: Float
    let color: SIMD4<Float>
}

public struct Halo: DrawnEffect {
    private enum CodingKeys: String, CodingKey { case radius, color }
    private static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)
    private let storage: RecordStorage<HaloRecord>
    public var radius: EffectLength
    public var color: EffectColor

    public init(radius: EffectLength = 24, color: EffectColor = .white) throws(RenderingError) {
        storage = try RecordStorage<HaloRecord>(fields: [.init("radius", \.radius), .init("color", \.color)])
        (self.radius, self.color) = (radius, color)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(radius: values.decode(EffectLength.self, forKey: .radius), color: values.decode(EffectColor.self, forKey: .color))
    }

    public var authoredColors: [EffectColor] { [color] }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.radius == rhs.radius && lhs.color == rhs.color }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = HaloRecord(radius: Float(frame.points(radius)), color: color.displayP3(in: frame.context))
        return EffectDraw(record, in: Self.shaders, storage: storage)
    }
}
```

The shader declares the same record and one function. The macros generate entries for a view and a texture.

```metal
#include "view.h"

struct HaloRecord {
    float radius;
    float4 color;
};

static inline auto drawn(const thread HaloRecord& halo, const Site at) -> float4 {
    const float coverage = metal::saturate((halo.radius - metal::length(at.centered())) / at.pixel);
    const shading_color_encoding p3{shading_color_primaries_display_p3, shading_color_transfer_linear};
    const float4 light = display_decoded(premultiply(halo.color, coverage), p3);
    return coverage > 0.0F ? at.shown(source_over(at.linear(at.color), light)) : at.color;
}

INSTANTIATE_EFFECT(HaloRecord);
INSTANTIATE_VIEW(HaloRecord);
```

To vary a record member with a field, pass `Varying.members(at:storage:)` to `EffectDraw` as `members:`. For a table following the record, pass `RecordRows(rows)` as `payload:`.

Register the type in a `DesignCatalog` and pass it as `knowing:` when reading and writing. The name `"halo"` can stay the same if the Swift type moves or changes its name. Use `UnkeptEffect` when the effect requires code or a prepared texture that a document cannot store.
