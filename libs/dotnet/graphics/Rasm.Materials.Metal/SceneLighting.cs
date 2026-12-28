using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture in light, as pixels or as a texture its caller keeps. Pixels with a color encoding are read into linear light")]
public readonly union LightPicture(PixelFrame, TextureLease);

// --- [LAMPS]

public closed record LampShape {
    public sealed record Rectangle(float Width, float Height) : LampShape;

    public sealed record Ellipse(float Width, float Height) : LampShape;

    public sealed record Sphere(float Radius) : LampShape;

    [Description("Lies along the right of the lamp")]
    public sealed record Tube(float Length, float Radius) : LampShape;

    [Description("So far away that its light comes from one direction, whatever its position. The sun covers a radius of 0.27 degrees")]
    public sealed record Distant(UnitsNet.Angle Radius) : LampShape;
}

public closed record LampSpectrum {
    [Description("A glowing body, as a filament, flame or ember")]
    public sealed record Thermal(UnitsNet.Temperature Temperature) : LampSpectrum;

    public sealed record Daylight(UnitsNet.Temperature Temperature) : LampSpectrum;

    [Description("Power of a measured lamp in any unit, evenly spaced from the shortest wavelength")]
    public sealed record Measured(UnitsNet.Length Shortest, UnitsNet.Length Interval, Seq<float> Power) : LampSpectrum;

    internal lamp_emitter Parameters
        => this switch {
            Thermal { Temperature: var temperature } => new() { spectrum = lamp_spectrum.thermal, temperature = (float)temperature.Kelvins },
            Daylight { Temperature: var temperature } => new() { spectrum = lamp_spectrum.daylight, temperature = (float)temperature.Kelvins },
            Measured measured => new() { spectrum = lamp_spectrum.sampled, sampled = Sampled(measured) },
        };

    private static metal_sampled_spectrum Sampled(Measured lamp) {
        metal_sampled_spectrum held = default;
        Span<float> lanes = MemoryMarshal.Cast<metal_sampled_spectrum, float>(new Span<metal_sampled_spectrum>(ref held));
        Span<float> bins = lanes[2..];
        float step = float.Max(lamp.Power.Count - 1, 1) / float.Max(int.Min(lamp.Power.Count, bins.Length) - 1, 1);
        (lanes[0], lanes[1]) = ((float)lamp.Shortest.Micrometers, step * (float)lamp.Interval.Micrometers);
        for (int bin = 0; bin < int.Min(lamp.Power.Count, bins.Length); bin++) {
            (float sum, float weight) = lamp.Power.Map((power, at) => (Power: power, Share: float.Max(0f, 1f - float.Abs(at - bin * step) / step)))
                .Fold((Sum: 0f, Weight: 0f), static (total, row) => (total.Sum + row.Share * row.Power, total.Weight + row.Share));
            bins[bin] = sum / weight;
        }

        return held;
    }
}

[Description("Power of the cosine off the axis of a face, 0 for an even softbox, or the measured intensity of a luminaire: the angle off its axis across from 0 to 180 degrees, the turn about it down")]
public readonly union LampBeam(float, LightPicture);

[Description("A window, blind, leaves or card that hides what lies behind it, lamps and surroundings alike, in units of the rig. It is itself not in the picture")]
public sealed record LampMask(float Width, float Height) {
    [Description("Light each part lets pass, in color, and its rim goes on outside. None for a dark card, which passes nothing inside its rim")] public Option<LightPicture> Picture { get; init; }
    [Description("Where its middle stands")] public Vector3 Position { get; init; }
    public Quaternion Turn { get; init; } = Quaternion.Identity;
    [Description("Goes on over the whole plane in place of its rim")] public bool Repeats { get; init; }

    [Description("Turned from where it stands to face a point, upright under +z unless another direction is given")]
    public LampMask Aimed(Vector3 at, Vector3 up = default) => this with { Turn = SceneLamp.Facing(Position, at, up) };

    internal static LampMask Of(StudioCard card) {
        float distance = SceneLamp.Radius * card.Distance;
        float side = 2f * distance * float.Tan(0.5f * (float)card.Size.Radians);
        return new LampMask(side, side / card.Aspect) { Position = distance * SceneLamp.Around(card.Azimuth, card.Elevation) }.Aimed(Vector3.Zero, Vector3.UnitY);
    }

    internal static LampMask Of(light_mask mask) {
        (float across, float up) = (mask.across.Length(), mask.up.Length());
        return new(2f * across, 2f * up) { Position = mask.center, Turn = SceneLamp.Basis(mask.across / across, mask.up / up), Repeats = mask.repeats is not 0 };
    }

    internal light_mask Parameters(Func<LightPicture, metal_filtered_texture> bound) => new() {
        picture = Picture.Map(bound).IfNone(default(metal_filtered_texture)),
        center = Position,
        repeats = Repeats ? 1u : 0u,
        across = 0.5f * Width * Vector3.Transform(Vector3.UnitX, Turn),
        up = 0.5f * Height * Vector3.Transform(Vector3.UnitY, Turn),
    };
}

[Description("A light with a size, in units of its rig. Its face shines along +z of its own axes, x to the right of its picture and y up")]
public sealed record SceneLamp(LampShape Shape, [property: Description("Light each point sends into each direction, linear Rec.709 in W/(m² sr)")] Vector3 Radiance) {
    public Vector3 Position { get; init; }
    public Quaternion Turn { get; init; } = Quaternion.Identity;
    public LampBeam Beam { get; init; } = 0f;
    [Description("Light across the face, which multiplies the radiance")] public Option<LightPicture> Picture { get; init; }
    [Description("Light at the rim of a face over that in its middle, less 1, at the same power: -0.6 as a softbox fades toward its rim, 0.3 as tubes around a frame")] public float Edge { get; init; }
    [Description("How much the light of a face rises toward its right and falls toward its left, as a share of its mean, at the same power")] public float Fade { get; init; }
    [Description("Power at each wavelength, for bodies that fluoresce. Omit for daylight filtered to the color of the lamp")] public Option<LampSpectrum> Spectrum { get; init; }

    [Description("Turned from where it stands to shine at a point, upright under +z unless another direction is given")]
    public SceneLamp Aimed(Vector3 at, Vector3 up = default) => this with { Turn = Facing(Position, at, up) };

    internal static Quaternion Facing(Vector3 from, Vector3 at, Vector3 up) {
        Vector3 facing = Vector3.Normalize(at - from);
        Vector3 upright = Seq(up == default ? Vector3.UnitZ : Vector3.Normalize(up), Vector3.UnitY, Vector3.UnitX).Find(axis => float.Abs(Vector3.Dot(axis, facing)) < 0.999f).IfNone(Vector3.UnitX);
        Vector3 right = Vector3.Normalize(Vector3.Cross(upright, facing));
        return Basis(right, Vector3.Cross(facing, right));
    }

    // --- [STUDIO]

    internal const float Radius = 0.5f;
    private const int ConeSteps = 1024;

    private static readonly Quaternion s_upright = Quaternion.CreateFromAxisAngle(Vector3.UnitZ, 0.5f * float.Pi);

    private static readonly Func<(UnitsNet.Angle Beam, float Blend), PixelFrame> s_cone = memoUnsafe<(UnitsNet.Angle Beam, float Blend), PixelFrame>(Cone);

    internal static Vector3 Around(UnitsNet.Angle azimuth, UnitsNet.Angle elevation) {
        (float right, float back) = float.SinCos((float)azimuth.Radians);
        (float up, float level) = float.SinCos((float)elevation.Radians);
        return new(level * right, up, level * back);
    }

    internal static SceneLamp Of(StudioLamp lamp, float distance) {
        float half = 0.5f * (float)lamp.Size.Radians;
        (float sine, float wide) = (float.Sin(half), float.Tan(half));
        float tall = lamp.Emitter is StudioEmitter.Bulb or StudioEmitter.Sun ? wide : wide / lamp.Aspect;
        float seen = lamp.Emitter is StudioEmitter.Rectangle
            ? 2f / float.Pi * (wide / Slant(wide) * float.Atan(tall / Slant(wide)) + tall / Slant(tall) * float.Atan(wide / Slant(tall)))
            : wide * tall / (Slant(wide) * Slant(tall));
        bool upright = lamp.Aspect <= 1f;
        (float across, float up) = upright ? (2f * distance * tall, 2f * distance * wide) : (2f * distance * wide, 2f * distance * tall);
        float fade = (lamp.Fade - 1f) / (lamp.Fade + 1f);
        SceneLamp facing = new SceneLamp(lamp.Emitter switch {
            StudioEmitter.Disc => new LampShape.Ellipse(across, up),
            StudioEmitter.Rectangle => new LampShape.Rectangle(across, up),
            StudioEmitter.Bulb => new LampShape.Sphere(distance * sine),
            StudioEmitter.Sun => new LampShape.Distant(lamp.Size / 2),
        }, Shining(lamp.Light, lamp.Stops) / seen) {
            Position = distance * Around(lamp.Azimuth, lamp.Elevation),
            Beam = lamp.Coned ? new LightPicture(s_cone((lamp.Beam, lamp.Blend))) : 0f,
            Edge = float.Clamp(lamp.Edge - 1f, -1f, 0.5f),
            Fade = upright ? fade : -fade,
            Spectrum = lamp.Temperature.Kelvins > 0d && lamp.Gel.Light == Vector3.One ? Some<LampSpectrum>(new LampSpectrum.Thermal(lamp.Temperature)) : None,
        }.Aimed(Vector3.Zero, Vector3.UnitY);
        return upright ? facing with { Turn = facing.Turn * s_upright } : facing;

        static float Slant(float side) => float.Sqrt(1f + side * side);
    }

    internal static Vector3 Shining(Vector3 color, float stops)
        => Vector3.Dot(Gamut.StandardRgb.Luminance, color) switch { > 0f and var luminance => float.Exp2(stops) / luminance * color, _ => Vector3.Zero };

    private static PixelFrame Cone((UnitsNet.Angle Beam, float Blend) cone) {
        float edge = float.Cos(0.5f * (float)cone.Beam.Radians);
        float fade = float.Max((1f - edge) * cone.Blend, float.Epsilon);
        return PixelFrame.Row([.. Enumerable.Range(0, ConeSteps).Select(at => {
            float share = float.Clamp((float.CosPi((at + 0.5f) / ConeSteps) - edge) / fade, 0f, 1f);
            return new Vector4(new Vector3(share * share * (3f - 2f * share)), 1f);
        })], new PixelContent.Values()).ThrowIfFail();
    }

    // --- [NATIVE]

    internal Seq<LightPicture> Pictures
        => Picture.ToSeq() + (Beam switch { LightPicture profile => Seq(profile), float => Seq<LightPicture>() });

    internal static SceneLamp Of(metal_light light) {
        (float across, float up) = (light.across.Length(), light.up.Length());
        return light.shape switch {
            metal_light_shape.rectangle => Turned(new LampShape.Rectangle(2f * across, 2f * up)),
            metal_light_shape.ellipse => Turned(new LampShape.Ellipse(2f * across, 2f * up)),
            metal_light_shape.sphere => Turned(new LampShape.Sphere(across)),
            metal_light_shape.tube => Turned(new LampShape.Tube(2f * across, up)),
            metal_light_shape.distant => new SceneLamp(new LampShape.Distant(UnitsNet.Angle.FromRadians(light.angular_radius)), light.radiance) { Position = light.center }.Aimed(Vector3.Zero),
        };

        SceneLamp Turned(LampShape shape)
            => new(shape, light.radiance) { Position = light.center, Turn = Basis(light.across / across, light.up / up), Beam = light.focus, Edge = light.edge, Fade = light.fade };
    }

    internal metal_light Parameters(Func<LightPicture, metal_filtered_texture> bound, uint emitter) {
        (Vector3 right, Vector3 up, Vector3 facing) = (Vector3.Transform(Vector3.UnitX, Turn), Vector3.Transform(Vector3.UnitY, Turn), Vector3.Transform(Vector3.UnitZ, Turn));
        metal_light shared = new() {
            picture = Picture.Map(bound).IfNone(default(metal_filtered_texture)),
            profile = Beam switch { LightPicture profile => bound(profile), float => default },
            focus = Beam switch { float power => power, LightPicture => 0f },
            center = Position,
            radiance = Radiance,
            edge = Edge,
            fade = Fade,
            emitter = emitter,
        };
        return Shape switch {
            LampShape.Rectangle face => shared with { shape = metal_light_shape.rectangle, across = 0.5f * face.Width * right, up = 0.5f * face.Height * up },
            LampShape.Ellipse face => shared with { shape = metal_light_shape.ellipse, across = 0.5f * face.Width * right, up = 0.5f * face.Height * up },
            LampShape.Sphere ball => shared with { shape = metal_light_shape.sphere, across = ball.Radius * right, up = ball.Radius * up },
            LampShape.Tube tube => shared with { shape = metal_light_shape.tube, across = 0.5f * tube.Length * right, up = tube.Radius * up },
            LampShape.Distant far => shared with { shape = metal_light_shape.distant, center = -facing, across = right, up = up, angular_radius = (float)far.Radius.Radians },
        };
    }

    internal static Quaternion Basis(Vector3 right, Vector3 up) {
        Vector3 facing = Vector3.Cross(right, up);
        return Quaternion.CreateFromRotationMatrix(new Matrix4x4(right.X, right.Y, right.Z, 0f, up.X, up.Y, up.Z, 0f, facing.X, facing.Y, facing.Z, 0f, 0f, 0f, 0f, 1f));
    }
}

// --- [SURROUNDINGS]

public closed record SceneSurroundings {
    [Description("Sky, glow along the horizon and an upright strip of light, each a radiance in linear Rec.709 and W/(m² sr). As a photographer lights a sample until stated otherwise")]
    public sealed record Backdrop : SceneSurroundings {
        private static readonly metal_studio s_usual = NativeLighting.Presets.Head.Map(NativeLighting.Preset).IfNone(default(material_light_rig)).backdrop;

        public Vector3 Sky { get; init; } = s_usual.sky;
        [Description("Share of the sky that comes from below")] public float Ground { get; init; } = s_usual.ground;
        public Vector3 Horizon { get; init; } = s_usual.horizon;
        [Description("Sine of the angle the glow stands above level")] public float HorizonHeight { get; init; } = s_usual.horizon_height;
        [Description("Sine over which the glow falls to a third")] public float HorizonWidth { get; init; } = s_usual.horizon_width;
        public Vector3 Softbox { get; init; } = s_usual.softbox;
        [Description("Share of its direction the strip stands to the right")] public float SoftboxSide { get; init; } = s_usual.softbox_side;
        [Description("Share of direction over which the strip falls to a third")] public float SoftboxWidth { get; init; } = s_usual.softbox_width;

        [Description("The same light from everywhere")]
        public static Backdrop Even(Vector3 radiance) => new() { Sky = radiance, Ground = 1f, Horizon = Vector3.Zero, Softbox = Vector3.Zero };

        internal static Backdrop Of(metal_studio studio) => new() {
            Sky = studio.sky, Ground = studio.ground, Horizon = studio.horizon, HorizonHeight = studio.horizon_height, HorizonWidth = studio.horizon_width,
            Softbox = studio.softbox, SoftboxSide = studio.softbox_side, SoftboxWidth = studio.softbox_width,
        };

        internal metal_studio Parameters => new() {
            sky = Sky, ground = Ground, horizon = Horizon, horizon_height = HorizonHeight, horizon_width = HorizonWidth,
            softbox = Softbox, softbox_side = SoftboxSide, softbox_width = SoftboxWidth,
        };
    }

    [Description("Photographed surroundings as an equirectangular map")]
    public sealed record Panorama(LightPicture Map) : SceneSurroundings {
        [Description("From the scene to the map")] public Quaternion Turn { get; init; } = Quaternion.Identity;
        [Description("Factor on the sun of the map, which stands as a lamp of its own and casts shadows. 0 gives it the light of a clear sky at its height, for the many files that cut it off")]
        public float Sun { get; init; } = 1f;
    }
}

public sealed unsafe record SceneLighting(SceneSurroundings Surroundings, params Seq<SceneLamp> Lamps) {
    [Description("Lightings that state lamps and surroundings together. The lamps of any go with the surroundings of any other")]
    public static Seq<(string Title, SceneLighting Lighting)> Items { get; } = NativeLighting.Presets.Map(static preset => (preset.Title, Of(NativeLighting.Preset(preset)))).Strict();

    [Description("Key and fill as a photographer sets them around a sample of any size")]
    public static SceneLighting Photographic => Items[0].Lighting;

    private static SceneLighting Of(material_light_rig rig)
        => new(SceneSurroundings.Backdrop.Of(rig.backdrop), toSeq(new ReadOnlySpan<metal_light>(rig.lights.first, (int)rig.lights.count).ToArray()).Map(static light => SceneLamp.Of(light)).Strict()) {
            Masks = toSeq(new ReadOnlySpan<light_mask>(rig.masks.first, (int)rig.masks.count).ToArray()).Map(static mask => LampMask.Of(mask)).Strict(),
            Gain = rig.gain,
        };

    [Description("A named studio setup around a subject one unit across, its front toward +z and its top toward +y, before the photographer's backdrop unless it states an even light of its own. A white card that faces the key sends back a radiance of 1. Cards of the setup hold light back, and what a pale one returns is left out")]
    public static SceneLighting Of(StudioRig rig)
        => new(rig.Sky.Level > 0f ? SceneSurroundings.Backdrop.Even(SceneLamp.Shining(rig.Sky.Light, float.Log2(rig.Sky.Level))) : new SceneSurroundings.Backdrop(),
            rig.Lamps.Map(lamp => SceneLamp.Of(lamp, SceneLamp.Radius * rig.Distance)).Strict()) { Masks = rig.Cards.Map(static card => LampMask.Of(card)).Strict() };

    [Description("Every lamp and mask turned about the middle, under surroundings that stand still. A quarter turn about +x brings the front of a setup from +z to -y and its top to +z")]
    public SceneLighting Turned(Quaternion turn)
        => this with {
            Lamps = Lamps.Map(lamp => lamp with { Position = Vector3.Transform(lamp.Position, turn), Turn = turn * lamp.Turn }).Strict(),
            Masks = Masks.Map(mask => mask with { Position = Vector3.Transform(mask.Position, turn), Turn = turn * mask.Turn }).Strict(),
        };

    [Description("What stands before every lamp and the surroundings, up to 8. A bar behind a leaf hides nothing twice")] public Seq<LampMask> Masks { get; init; }
    [Description("Factor on the light of the surroundings")] public Vector3 Gain { get; init; } = Vector3.One;
    [Description("Length one unit of a lamp's position and size stands for. Omit to fit the rig to the scene it lights, around its middle")] public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Texels along each edge of the map the surroundings are sampled from, a power of 2. Omit for 512")] public Option<uint> Side { get; init; }
    [Description("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32. Omit for 128")] public Option<uint> FilteredSide { get; init; }

    internal Seq<LightPicture> Pictures
        => (Lamps.Bind(static lamp => lamp.Pictures) + Masks.Choose(static mask => mask.Picture) + (Surroundings is SceneSurroundings.Panorama { Map: var map } ? Seq(map) : [])).Distinct().Strict();
}

internal sealed unsafe class NativeLighting : IDisposable {
    private delegate Fin<T> RigCall<T>(material_light_rig* rig);

    private readonly MaterialLibrary _library;
    private HashMap<LightPicture, TextureLease> _pictures;
    private SceneLighting _rig;

    internal NativeResource Native { get; }

    private NativeLighting(MetalMaterials library, nint lighting, SceneLighting rig, HashMap<LightPicture, TextureLease> pictures) {
        (_library, _rig, _pictures) = (library, rig, pictures);
        Native = new NativeResource(lighting, address => {
            MetalMaterials.Interface->lighting_destroy((material_lighting*)address);
            _ = toSeq(_pictures.Values).Iter(static lease => lease.Dispose());
        }, library.Native);
    }

    public void Dispose() => Native.Dispose();

    internal Unit Detached() => toSeq(_pictures.Values).Iter(static lease => ignore(lease.Detached()));

    // --- [PRESETS]

    internal static Seq<MaterialPreset> Presets => MaterialListing.Current.Record(nameof(material_light_rig)).Map(static record => record.Presets).IfNone([]);

    internal static material_light_rig Preset(MaterialPreset preset) => new MaterialPreset<material_light_rig>(preset.Name).Value;

    // --- [STATING]

    internal static IO<NativeLighting> Of(MetalMaterials library, TexturePool textures, SceneLighting rig)
        => (from pictures in Pictured(textures, rig, HashMap<LightPicture, TextureLease>())
            from lighting in IO.lift(() => Stated(rig, pictures, stated => library.Created((native, error) => {
                material_lighting* made = null;
                return (MetalMaterials.Interface->lighting_create(native, stated, &made, error), (nint)made);
            }, nameof(SceneLighting), made => new NativeLighting(library, made, rig, pictures))))
            select lighting).BracketFail();

    [Description("Takes another rig. A map of the same surroundings stays, so a lamp that moves costs next to nothing")]
    internal IO<Unit> Edited(TexturePool textures, SceneLighting rig)
        => rig == _rig ? unitIO
            : (from pictures in Pictured(textures, rig, _pictures)
               from edited in IO.lift(() => Stated(rig, pictures, stated => Native.Retained(address => _library.Called((_, error) =>
                   (MetalMaterials.Interface->lighting_edit((material_lighting*)address, stated, error), unit), nameof(SceneLighting)))))
               from replaced in IO.lift(() => {
                   ignore(toSeq(_pictures.Filter((picture, _) => !pictures.ContainsKey(picture)).Values).Iter(static lease => lease.Dispose()));
                   (_rig, _pictures) = (rig, pictures);
               })
               select replaced).BracketFail();

    private static IO<HashMap<LightPicture, TextureLease>> Pictured(TexturePool textures, SceneLighting rig, HashMap<LightPicture, TextureLease> held)
        => rig.Pictures.MapM(picture => held.Find(picture).Match(Some: IO.pure, None: () => use(IO.lift(() => Leased(textures, picture)))).Map(lease => (picture, lease)))
            .Map(static rows => toHashMap(rows));

    private static Fin<TextureLease> Leased(TexturePool textures, LightPicture picture)
        => picture switch {
            PixelFrame { Content.Encoding.IsSome: true } colors => textures.Leased(colors, ColorEncoding.LinearSrgb),
            PixelFrame values => textures.Leased(values),
            TextureLease lease => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)),
        };

    private static Fin<T> Stated<T>(SceneLighting rig, HashMap<LightPicture, TextureLease> pictures, RigCall<T> call) {
        using PinnedMemory pins = new();
        Seq<LampSpectrum> spectra = rig.Lamps.Choose(static lamp => lamp.Spectrum).Distinct().Strict();
        HashMap<LampSpectrum, uint> places = toHashMap(spectra.Map(static (spectrum, at) => (spectrum, (uint)at + 1u)));
        metal_light[] lamps = [.. rig.Lamps.Map(lamp => lamp.Parameters(Bound, lamp.Spectrum.Bind(places.Find).IfNone(0u)))];
        light_mask[] masks = [.. rig.Masks.Map(mask => mask.Parameters(Bound))];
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

        metal_filtered_texture Bound(LightPicture picture) => new() { handle = (ulong)(nint)pictures[picture].Texture.Handle };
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
