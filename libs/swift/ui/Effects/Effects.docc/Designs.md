# [DESIGNS]

Keep a chain of effects as a document, change it, send it and draw it again.

## [01]-[POSTER]

`Design` holds one JSON document. Every effect, mask, field, layer and grade is written into it by the names its shader and C headers use, so another language reads the same document.

This poster takes twelve effects. Its mask, painted by hand, drives a grade, the dirt of a glare and a warp. Its clip drives the density of the stars. Its title and seal share a lamp, and `Halo` comes from another package:

```swift
struct Poster: Codable {
    var title: String
    var effects: EffectChain
}

func look(painted: CGImage, clip: ClipDecoder) -> EffectChain {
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
        Halo()
        LensFlare()
        Sharpen()
        WornFilm()
    }
}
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

### [01.1]-[EDIT]

Places name one value by the keys that lead to it, with an effect by its name or its number (`effects[7]`). `Design` is a value, so an undo stack is a list of designs:

```swift
var history = [try Design(Poster(title: "Night market", effects: look(painted: painted, clip: clip)))]

func edit(_ place: String, _ value: some Codable) throws { history.append(try history[history.count - 1].setting(place, to: value)) }

try edit("effects.sign.gas", EffectColor.stated(.orange))
try edit("lamps.lamp.intensity", Float(6))
history.removeLast(min(40, history.count - 1))
```

`lamps.lamp.intensity` changes both layers. `setting` also takes a whole chain at `effects`, for a view that edits the Swift value, and keeps what the document states beyond this build.

### [01.2]-[SEND]

`write` saves pictures held in memory as OpenEXR beside the document. `gatheringFiles` also copies the clips and pictures it names into that folder:

```swift
let saved = try await history[history.count - 1].write(to: folder.appending(component: "poster.json"), gatheringFiles: true, using: queue)
```

`openingClips` opens the clips a document names. Effects this build lacks draw nothing, stay in the document as they were stated and answer why:

```swift
let received = try Design(contentsOf: url)
let clips = await received.openingClips(using: queue)
let poster = try received.value(Poster.self, knowing: clips)
let reasons = poster.effects.refusals(in: EffectFrame(size: size)).map(\.description)
```

`refusals` also names a missing clip, and a number outside its range, which draws at its limit and stays in the document as it was stated.

### [01.3]-[FIND]

`matches` finds a design by words of its title, its effects, its fields and its choices:

```swift
let found = try designs.map { url in try Design(contentsOf: url) }.filter { design in design.matches("neon market") }
```

### [01.4]-[FILM]

`ImageEffectChain` reads the same `effects` and draws them over every frame of a clip:

```swift
let shown = try received.value(ImageEffectChain.self, at: "effects", knowing: clips)
try await renderer.export([ClipCut(take)], through: shown, to: film, showing: size)
```

### [01.5]-[LOOPING_NOISE]

For a four-second background, give Perlin noise a rate of change and set `Noise.period` to 4 seconds. Keep the field in place as its shape changes.

```swift
let cloud = Noise(changesPerSecond: 2, period: 4)
let background = NoiseField(noise: cloud)
```

The pattern returns to its starting point at four seconds. End the clip just before that frame so the first frame plays once per loop. A period of zero lets the pattern evolve without a loop. `drift` moves the field through space independently, so an arbitrary drift can leave a visible jump at the cut.

## [02]-[OWN_EFFECTS]

`Effect` refines `Codable`, so Swift can encode and decode an effect whose members are `Codable`. A design names the effect by its type. Give the shader record the same name and layout as `HaloRecord`, with a radius in points and a Display P3 color.

```swift
private struct HaloRecord {
    let radius: Float
    let color: SIMD4<Float>
}

public struct Halo: DrawnEffect {
    public var radius: EffectLength
    public var color: EffectColor

    public init(radius: EffectLength = 24, color: EffectColor = .white) { (self.radius, self.color) = (radius, color) }

    public var authoredColors: [EffectColor] { [color] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(HaloRecord(radius: Float(frame.points(radius)), color: color.displayP3(in: frame.context)), in: ShaderBundle(.module, digest: shaderInterfaceDigest))
    }
}
```

- Use `@DefaultedCodable` from `Encoding` to supply a property’s declared default when a document omits it
- For a field that controls a number, pass `Varying.members(at:)` to `EffectDraw` as `members:`. For a table of values after the record, pass `RecordRows(rows)` as `payload:`
- `DesignCatalog` in `knowing:` gives a type a name of its own (`["halo": Halo.self]`), which stays when the type is renamed or moved
- `UnkeptEffect` marks an effect made of code or of a prepared texture, and a design that holds one refuses it by name
