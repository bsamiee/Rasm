using System.ComponentModel;
using System.Numerics;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Forming;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAMPS]

[Description("A lamp of a scene, with what pictures and a spectrum add to its light")]
public sealed record SceneLamp(EffectLamp Lamp) {
    [Description("Light across its face, which multiplies its radiance")] public Option<Picture> Picture { get; init; }
    [Description("Measured intensity of a luminaire in place of the focus of a face: the angle off its axis across from 0 to 180 degrees, the turn about it down")] public Option<Picture> Profile { get; init; }
    [Description("Power at each wavelength, which shifts colors as a tube or a diode does and lets bodies fluoresce. Omit for daylight filtered to the color of the lamp")] public Option<LampEmitter> Emitter { get; init; }

    public static implicit operator SceneLamp(EffectLamp lamp) => new(lamp);
}

[Description("A window, blind, leaves or card that hides what lies behind it, lamps and surroundings alike. It faces along across × up and is itself not in the picture")]
public sealed record LampMask(Vector3 Center, [property: Description("Half its width")] Vector3 Across, [property: Description("Half its height")] Vector3 Up) {
    [Description("Light each part lets pass, in color, and its rim goes on outside. None for a dark card, which passes nothing inside its rim")] public Option<Picture> Picture { get; init; }
    [Description("Goes on over the whole plane in place of its rim")] public bool Repeats { get; init; }

    [Description("A mask of a width and a height that stands at one place and faces another, upright under +z unless another direction is given")]
    public static LampMask Aimed(Vector3 from, Vector3 at, Vector2 size, Vector3 up = default) {
        EffectLamp.Face face = EffectLamp.Aimed(from, at, size, Vector3.Zero, up);
        return new(face.Center, face.Across, face.Up);
    }
}

// --- [SURROUNDINGS]

public closed record SceneSurroundings {
    [Description("Sky, glow along the horizon and an upright strip of light, each a radiance in linear Rec.709 and W/(m² sr). As a photographer lights a sample until stated otherwise")]
    public sealed record Backdrop : SceneSurroundings {
        private static readonly metal_studio s_usual = MaterialListing.Current.Presets<material_light_rig>().Head.Bind(static preset => preset.Value<material_light_rig>()).Map(static rig => rig.backdrop).IfNone(default(metal_studio));

        private readonly metal_studio _held;

        public Backdrop() : this(s_usual) { }

        internal Backdrop(metal_studio held) => _held = held;

        public Vector3 Sky { get => _held.sky; init => _held.sky = value; }
        [Description("Share of the sky that comes from below")] public float Ground { get => _held.ground; init => _held.ground = value; }
        public Vector3 Horizon { get => _held.horizon; init => _held.horizon = value; }
        [Description("Sine of the angle the glow stands above level")] public float HorizonHeight { get => _held.horizon_height; init => _held.horizon_height = value; }
        [Description("Sine over which the glow falls to a third")] public float HorizonWidth { get => _held.horizon_width; init => _held.horizon_width = value; }
        public Vector3 Softbox { get => _held.softbox; init => _held.softbox = value; }
        [Description("Share of its direction the strip stands to the right")] public float SoftboxSide { get => _held.softbox_side; init => _held.softbox_side = value; }
        [Description("Share of direction over which the strip falls to a third")] public float SoftboxWidth { get => _held.softbox_width; init => _held.softbox_width = value; }

        internal metal_studio Parameters => _held;

        [Description("The same light from everywhere")]
        public static Backdrop Even(Vector3 radiance) => new() { Sky = radiance, Ground = 1f, Horizon = Vector3.Zero, Softbox = Vector3.Zero };
    }

    [Description("Photographed surroundings as an equirectangular map, +z at its top, +x in its middle and +y to the left of that")]
    public sealed record Panorama(Picture Map) : SceneSurroundings {
        [Description("From the scene to the map")] public Quaternion Turn { get; init; } = Quaternion.Identity;
        [Description("Factor on the sun of the map, which stands as a lamp of its own and casts shadows. 0 gives it the light of a clear sky at its height, for the many files that cut it off")]
        public float Sun { get; init; } = 1f;
    }
}

public sealed record SceneLighting(SceneSurroundings Surroundings, params Seq<SceneLamp> Lamps) {
    private const float Radius = 0.5f;
    private const int ConeSteps = 1024;

    private static readonly Func<(UnitsNet.Angle Beam, float Blend), Picture> s_cone = memoUnsafe<(UnitsNet.Angle Beam, float Blend), Picture>(Coned);

    [Description("Lightings that state lamps and surroundings together, the usual one first. The lamps of any go with the surroundings of any other")]
    public static Seq<Preset<SceneLighting>> Presets { get; } = MaterialListing.Current.Presets<material_light_rig>()
        .Choose(static preset => preset.Value<material_light_rig>().Map(rig => new Preset<SceneLighting>(preset.Name, preset.Title, Of(rig)) { Source = preset.Source, Synonyms = preset.Synonyms })).Strict();

    [Description("Key and fill as a photographer sets them around a sample of any size")]
    public static SceneLighting Photographic => Presets[0].Value;

    [Description("What stands before every lamp and the surroundings, up to 8. A bar behind a leaf hides nothing twice")] public Seq<LampMask> Masks { get; init; }
    [Description("Factor on the light of the surroundings")] public Vector3 Gain { get; init; } = Vector3.One;
    [Description("Luminance the picture shows as 1, by which a screen or a flame glows beside the lamps")] public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(1);
    [Description("Length that each meter of its lamps and masks stands for, so a setup for a subject one meter across lights one of any size. Omit to fit it to the scene, around its middle")] public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Texels along each edge of the map the surroundings are sampled from, a power of 2. Omit for 512")] public Option<uint> Side { get; init; }
    [Description("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32. Omit for 128")] public Option<uint> FilteredSide { get; init; }

    internal Seq<Picture> Pictures
        => (Lamps.Bind(static lamp => lamp.Picture.ToSeq() + lamp.Profile.ToSeq()) + Masks.Choose(static mask => mask.Picture) + (Surroundings is SceneSurroundings.Panorama { Map: var map } ? Seq(map) : [])).Distinct().Strict();

    [Description("Every lamp and mask turned about the middle, under surroundings that stand still. A quarter turn about +x brings the front of a setup from +z to -y and its top to +z")]
    public SceneLighting Turned(Quaternion turn) {
        Matrix4x4 frame = Matrix4x4.CreateFromQuaternion(turn);
        return this with {
            Lamps = Lamps.Map(lamp => lamp with { Lamp = lamp.Lamp.Placed(frame) }).Strict(),
            Masks = Masks.Map(mask => mask with { Center = Vector3.Transform(mask.Center, frame), Across = Vector3.TransformNormal(mask.Across, frame), Up = Vector3.TransformNormal(mask.Up, frame) }).Strict(),
        };
    }

    private static unsafe SceneLighting Of(material_light_rig rig)
        => new(new SceneSurroundings.Backdrop(rig.backdrop), toSeq(new ReadOnlySpan<metal_light>(rig.lights.first, (int)rig.lights.count).ToArray()).Map(static light => (SceneLamp)EffectLamp.Of(light)).Strict()) {
            Masks = toSeq(new ReadOnlySpan<light_mask>(rig.masks.first, (int)rig.masks.count).ToArray()).Map(static mask => new LampMask(mask.center, mask.across, mask.up) { Repeats = mask.repeats is not 0u }).Strict(),
            Gain = rig.gain,
        };

    // --- [STUDIO]

    [Description("A named studio setup around a subject one meter across, its front toward +z and its top toward +y, under the sky it states, which is even here, and in the dark without one. A white card that faces the key sends back a radiance of 1. Cards of the setup hold light back, and what a pale one returns is left out")]
    public static SceneLighting Of(StudioRig rig)
        => new(SceneSurroundings.Backdrop.Even(rig.Sky.Light), rig.Lamps.Map(lamp => Of(lamp, Radius * rig.Distance)).Strict()) {
            Masks = rig.Cards.Map(static card => {
                (float distance, float side) = (Radius * card.Distance, card.Distance * float.Tan(0.5f * (float)card.Size.Radians));
                return LampMask.Aimed(distance * card.Toward, Vector3.Zero, new(side, side / card.Aspect), Vector3.UnitY);
            }).Strict(),
            White = UnitsNet.Luminance.FromCandelasPerSquareMeter((double)rig.Illuminance.Lux / double.Pi),
        };

    private static SceneLamp Of(StudioLamp lamp, float distance) {
        float half = float.Clamp(0.5f * (float)lamp.Size.Radians, 0.00465f, 1.5f);
        float wide = float.Tan(half);
        float tall = lamp.Emitter is StudioEmitter.Bulb or StudioEmitter.Sun ? wide : wide / lamp.Aspect;
        float seen = lamp.Emitter is StudioEmitter.Rectangle
            ? 2f / float.Pi * (wide / Slant(wide) * float.Atan(tall / Slant(wide)) + tall / Slant(tall) * float.Atan(wide / Slant(tall)))
            : wide * tall / (Slant(wide) * Slant(tall));
        (Vector3 center, Vector3 radiance) = (distance * lamp.Toward, lamp.Light / seen);
        return new SceneLamp(lamp.Emitter switch {
            StudioEmitter.Disc or StudioEmitter.Rectangle => Softbox(),
            StudioEmitter.Bulb when lamp.Coned => Facing(),
            StudioEmitter.Bulb => new EffectLamp.Sphere(center, UnitsNet.Length.FromMeters(distance * float.Sin(half)), radiance),
            StudioEmitter.Sun => new EffectLamp.Distant(lamp.Toward, radiance) { Radius = UnitsNet.Angle.FromRadians(half) },
        }) {
            Profile = lamp.Coned ? Some(Cone(lamp.Beam, lamp.Blend)) : None,
            Emitter = lamp.Temperature.Kelvins > 0d && lamp.Gel.Light == Vector3.One ? Some(new LampEmitter { Spectrum = LampSpectrum.Thermal, Temperature = lamp.Temperature }) : None,
        };

        EffectLamp.Face Facing()
            => EffectLamp.Aimed(center, Vector3.Zero, 2f * distance * new Vector2(wide, tall), radiance, Vector3.UnitY) with { Round = lamp.Emitter is not StudioEmitter.Rectangle };

        EffectLamp Softbox() {
            EffectLamp.Face face = Facing() with { Edge = float.Clamp(lamp.Edge - 1f, -1f, 0.5f), Fade = (1f - lamp.Fade) / (1f + lamp.Fade) };
            return lamp.Aspect > 1f ? face : face with { Across = face.Up, Up = -face.Across, Fade = -face.Fade };
        }

        static float Slant(float side) => float.Sqrt(1f + side * side);
    }

    [Description("The profile of a spotlight: the whole angle it opens to, and the share of that over which its light falls off toward the rim")]
    public static Picture Cone(UnitsNet.Angle beam, float blend) => s_cone((beam, blend));

    private static Picture Coned((UnitsNet.Angle Beam, float Blend) cone) {
        float edge = float.Cos(0.5f * (float)cone.Beam.Radians);
        float fade = float.Max((1f - edge) * cone.Blend, float.Epsilon);
        return Picture.Of(PixelFrame.Row([.. Enumerable.Range(0, ConeSteps).Select(at => {
            float share = float.Clamp((float.CosPi((at + 0.5f) / ConeSteps) - edge) / fade, 0f, 1f);
            return new Vector4(new Vector3(share * share * (3f - 2f * share)), 1f);
        })], new PixelContent.Values()).ThrowIfFail());
    }
}

internal sealed unsafe class NativeLighting : IDisposable {
    private delegate Fin<T> RigCall<T>(material_light_rig* rig);

    private readonly MetalMaterials _library;
    private readonly MetalRenderer _renderer;
    private HashMap<Picture, TextureLease> _pictures;
    private SceneLighting _rig;

    internal NativeResource Native { get; }

    private NativeLighting(MetalMaterials library, MetalRenderer renderer, nint lighting, SceneLighting rig, HashMap<Picture, TextureLease> pictures) {
        (_library, _renderer, _rig, _pictures) = (library, renderer, rig, pictures);
        Native = new NativeResource(lighting, address => {
            MetalMaterials.Interface->lighting_destroy((material_lighting*)address);
            _ = toSeq(_pictures.Values).Iter(static lease => lease.Dispose());
        }, library.Native);
    }

    public void Dispose() => Native.Dispose();

    internal Unit Detached() => toSeq(_pictures.Values).Iter(static lease => ignore(lease.Detached()));

    // --- [STATING]

    internal static IO<NativeLighting> Of(MetalMaterials library, MetalRenderer renderer, SceneLighting rig)
        => (from pictures in Pictured(renderer, rig, HashMap<Picture, TextureLease>())
            from lighting in IO.lift(() => Stated(rig, pictures, stated => library.Created((native, error) => {
                material_lighting* made = null;
                return (MetalMaterials.Interface->lighting_create(native, stated, &made, error), (nint)made);
            }, nameof(SceneLighting), made => new NativeLighting(library, renderer, made, rig, pictures))))
            select lighting).BracketFail();

    [Description("Takes another rig. A map of the same surroundings stays, so a lamp that moves costs next to nothing")]
    internal IO<Unit> Edited(SceneLighting rig)
        => rig == _rig ? unitIO
            : (from pictures in Pictured(_renderer, rig, _pictures)
               from edited in IO.lift(() => Stated(rig, pictures, stated => Native.Retained(address => _library.Called((_, error) =>
                   (MetalMaterials.Interface->lighting_edit((material_lighting*)address, stated, error), unit), nameof(SceneLighting)))))
               from replaced in IO.lift(() => {
                   ignore(toSeq(_pictures.Filter((picture, _) => !pictures.ContainsKey(picture)).Values).Iter(static lease => lease.Dispose()));
                   (_rig, _pictures) = (rig, pictures);
               })
               select replaced).BracketFail();

    private static IO<HashMap<Picture, TextureLease>> Pictured(MetalRenderer renderer, SceneLighting rig, HashMap<Picture, TextureLease> held)
        => rig.Pictures.MapM(picture => held.Find(picture).Match(Some: IO.pure, None: () => use(Leased(renderer, picture))).Map(lease => (picture, lease)))
            .Map(static rows => toHashMap(rows));

    [Description("A picture in linear light. One that is drawn, or a texture in another encoding, is rendered first")]
    private static IO<TextureLease> Leased(MetalRenderer renderer, Picture picture) {
        return picture switch {
            Picture.Image { Source: PixelSource.Held { Resource: TextureLease lease, Content.Encoding: var encoding } } when encoding.ForAll(static stated => stated == ColorEncoding.LinearSrgb)
                => IO.lift(() => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape))),
            Picture.Image { Source: PixelSource.Frame { Data: var frame } } => Filled(frame),
            _ => renderer.Rendered(picture).Bind(Filled),
        };

        IO<TextureLease> Filled(PixelFrame frame) => IO.lift(() => renderer.Textures.Leased(frame, frame.Content.Encoding.Map(static _ => ColorEncoding.LinearSrgb)));
    }

    private static Fin<T> Stated<T>(SceneLighting rig, HashMap<Picture, TextureLease> pictures, RigCall<T> call) {
        using PinnedMemory pins = new();
        Seq<LampEmitter> spectra = rig.Lamps.Choose(static lamp => lamp.Emitter).Distinct().Strict();
        HashMap<LampEmitter, uint> places = toHashMap(spectra.Map(static (spectrum, at) => (spectrum, (uint)at + 1u)));
        metal_light[] lamps = [.. rig.Lamps.Map(lamp => lamp.Lamp.Parameters() with { picture = Bound(lamp.Picture), profile = Bound(lamp.Profile), emitter = lamp.Emitter.Bind(places.Find).IfNone(0u) })];
        light_mask[] masks = [.. rig.Masks.Map(mask => new light_mask { picture = Bound(mask.Picture), center = mask.Center, across = mask.Across, up = mask.Up, repeats = mask.Repeats ? 1u : 0u })];
        lamp_emitter[] emitters = [.. spectra.Map(static spectrum => spectrum.Parameters)];
        material_light_rig shared = new() {
            lights = new() { first = pins.Of<metal_light>(lamps), count = (uint)lamps.Length },
            masks = new() { first = pins.Of<light_mask>(masks), count = (uint)masks.Length },
            emitters = new() { first = pins.Of<lamp_emitter>(emitters), count = (uint)emitters.Length },
            gain = rig.Gain, size = rig.Unit.Map(static unit => (float)unit.Meters).IfNone(0f), side = rig.Side.IfNone(0u), filtered_side = rig.FilteredSide.IfNone(0u),
        };
        return call(pins.Of<material_light_rig>(new[] {
            rig.Surroundings switch {
                SceneSurroundings.Backdrop backdrop => shared with { backdrop = backdrop.Parameters },
                SceneSurroundings.Panorama { Map: var map, Turn: var turn, Sun: var sun } => shared with { panorama = (void*)(nint)pictures[map].Texture.Handle, turn = turn, sun = sun },
            },
        }));

        metal_filtered_texture Bound(Option<Picture> picture) => new() { handle = picture.Map(held => (ulong)(nint)pictures[held].Texture.Handle).IfNone(0UL) };
    }

    // --- [READING]

    internal (metal_environment Environment, metal_light Sun, IMTLTexture Radiance, IMTLTexture Filtered) Environment
        => Native.Retained(static address => {
            void* radiance = null;
            void* filtered = null;
            metal_light sun = default;
            metal_environment environment = MetalMaterials.Interface->lighting_environment_read((material_lighting*)address, &radiance, &filtered, &sun);
            return (environment, sun, Texture(radiance), Texture(filtered));

            static IMTLTexture Texture(void* native) => Runtime.GetINativeObject<IMTLTexture>((nint)native, owns: false)!;
        });
}
