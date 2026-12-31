# [DESIGNS]

Keep a chain of effects as a document, change it, send it and draw it again.

## [01]-[POSTER]

`Design` holds one JSON document. It writes every effect, mask, field, layer, and grade under the names its shader and C headers use, so another language reads the same document.

Hand-painted masks drive a grade, glare dirt, and warp, and a clip drives star density. Title and seal share a lamp, and `Halo` comes from another package:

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

Colors following the appearance need an environment when written. Capture the environment once with the chain's colors, and write the design inside its scope:

```swift
let effects = try look(painted: painted, clip: clip)
let context = EffectContext(environment: environment, colors: effects.authoredColors)
let design = try context.withEncodingColors { try Design(Poster(title: "Night market", effects: effects), knowing: custom) }
```

Text given as `id` names an effect in the document. Shortened, the document reads:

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

Theme colors state a role, as in `{ "theme": "accent" }`. Limits and followers sit beside the effect they enclose, from the inside out, and `after` counts the limits inside a follower:

```json
{
  "effect": "glare", "name": "halation",
  "limits": [{ "mix": 0.5 }, { "mix": 0.8 }],
  "following": [{ "number": "effect_glare.glare.threshold", "field": "picture", "after": 1 }]
}
```

### [01.1]-[EDIT]

Places name one value by the keys leading to it, identifying an effect by name or index (`effects[7]`). `Design` is a value, so an undo stack is a list of designs:

```swift
var history = [design]

func edit(_ place: String, _ value: some Codable) throws { history.append(try history[history.count - 1].setting(place, to: value, knowing: custom)) }

try edit("effects.sign.gas", EffectColor.stated(.orange))
try edit("lamps.lamp.intensity", Float(6))
history.removeLast(min(40, history.count - 1))
```

`lamps.lamp.intensity` changes both layers. `setting` also takes a whole chain at `effects`, for a view that edits the Swift value, and keeps what the document states beyond this build.

### [01.2]-[SEND]

`write` saves pictures held in memory as OpenEXR beside the document. `gatheringFiles` also copies the clips and pictures the document names into that folder:

```swift
let saved = try await history[history.count - 1].write(to: folder.appending(component: "poster.json"), gatheringFiles: true, using: queue)
```

`openingClips` opens the clips a document names. Effects this build lacks draw nothing, stay in the document as stated, and report why:

```swift
let received = try Design(contentsOf: url)
let clips = await received.openingClips(using: queue)
let poster = try received.value(Poster.self, knowing: custom + clips)
let reasons = poster.effects.refusals(in: EffectFrame(size: size)).map(\.description)
```

Entries this build cannot read decode as `UnreadEffect`. Each keeps the whole entry, its name and wrappers included, writes it back unchanged and leaves effects beside it drawable. `refusals` also names missing clips, and numbers outside their range, which draw at their limit and stay in the document as stated.

Some effects draw from textures alone, such as a glyph page that follows a form or a grade in more than one draw. A view passes them through a surface, and `EffectDraw.inline(in:)` answers `.unsupported` with the reason.

### [01.3]-[FIND]

`matches` finds a design by words of its title, its effects, its fields and its choices:

```swift
let found = try designs.map { url in try Design(contentsOf: url) }.filter { design in design.matches("neon market") }
```

### [01.4]-[FILM]

`ImageEffectChain` reads the same `effects` and draws them over every frame of a clip:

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

Shader files hold the same record and one function. Macros generate entries for a view and a texture:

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

Extension points:
- Controlling fields pass `Varying.members(at:storage:)` to `EffectDraw` as `members:`, and trailing tables pass `RecordRows(rows)` as `payload:`
- `DesignCatalog` in `knowing:` gives a type a name of its own (`["halo": Halo.self]`), which stays when renamed or moved
- `UnkeptEffect` marks an effect made of code or of a prepared texture, and a design holding one refuses it by name
