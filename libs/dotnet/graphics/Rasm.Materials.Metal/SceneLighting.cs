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
using Rasm.Imaging.Skies;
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

[Description("A mask of a scene, with the picture that says what it lets through")]
public sealed record SceneMask(LampMask Mask) {
    [Description("Light each part lets pass, in color, and its rim goes on outside. None for a dark card, which passes nothing inside its rim")] public Option<Picture> Picture { get; init; }

    public static implicit operator SceneMask(LampMask mask) => new(mask);
}

// --- [SURROUNDINGS]

public closed record SceneSurroundings {
    [Description("A graded sky over its ground, or a room with a glow along its horizon and an upright strip of light, each a radiance in linear Rec.709 and W/(m² sr), with +z up")]
    public sealed record Backdrop(Studio Light) : SceneSurroundings {
        [Description("The same light from everywhere")]
        public static Backdrop Even(Vector3 radiance) => new(LightingSetup.Unlit.Room with { Sky = radiance, Ground = 1f });
    }

    [Description("An equal-area octahedral map in linear light with the sampling weight of each texel in alpha, down to one texel")]
    public sealed record Radiance : SceneSurroundings {
        internal Picture Map { get; }
        public Quaternion Turn { get; init; }

        public Radiance(TextureLease texture, Quaternion turn) => (Map, Turn) = (Picture.Of(texture, new PixelContent.Values()), turn);
    }

    [Description("Photographed surroundings as an equirectangular map, +z at its top, +x in its middle and +y to the left of that")]
    public sealed record Panorama(Picture Map) : SceneSurroundings {
        [Description("From the scene to the map")] public Quaternion Turn { get; init; } = Quaternion.Identity;
        [Description("Factor on the sun of the map, which stands as a lamp of its own and casts shadows. 0 gives it the light of a clear sky at its height, for the many files that cut it off")]
        public float Sun { get; init; } = 1f;
    }
}

public sealed record SceneLighting(SceneSurroundings Surroundings, params Seq<SceneLamp> Lamps) {
    [Description("Every stock setup around a subject one meter across, the usual one first. The lamps of any go with the surroundings of any other")]
    public static Seq<Preset<SceneLighting>> Presets { get; } = LightingSetup.Presets.Map(static preset => preset.Map(static setup => Of(setup))).Strict();

    [Description("Key and fill as a photographer sets them around a sample of any size")]
    public static SceneLighting Photographic { get; } = Of(LightingSetup.Photographic);

    [Description("What stands before every lamp and the surroundings, up to 8. A bar behind a leaf hides nothing twice")] public Seq<SceneMask> Masks { get; init; }
    [Description("Factor on the light of the surroundings")] public Vector3 Gain { get; init; } = Vector3.One;
    [Description("Luminance the picture shows as 1, by which a screen or a flame glows beside the lamps")] public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(1);
    [Description("Length that each meter of its lamps and masks stands for, so a setup for a subject one meter across lights one of any size. Omit to fit it to the scene, around its middle")] public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Texels along each edge of the map the surroundings are sampled from, a power of 2. Omit for 512")] public Option<uint> Side { get; init; }
    [Description("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32. Omit for 128")] public Option<uint> FilteredSide { get; init; }

    [Description("What appears in a reflection. Omit to reflect the lighting")] public Option<SceneSurroundings> Reflection { get; init; }
    [Description("What the camera sees beyond the scene. Omit to show the lighting")] public Option<SceneSurroundings> Background { get; init; }

    internal Seq<Picture> Pictures
        => (Lamps.Bind(static lamp => lamp.Picture.ToSeq() + lamp.Profile.ToSeq()) + Masks.Choose(static mask => mask.Picture) + (Seq(Surroundings) + Reflection.ToSeq() + Background.ToSeq()).Bind(static scene => scene switch {
            SceneSurroundings.Panorama panorama => Seq(panorama.Map),
            SceneSurroundings.Radiance sky => Seq(sky.Map),
            SceneSurroundings.Backdrop => Seq<Picture>(),
        })).Distinct().Strict();

    [Description("Every lamp and mask turned about the middle, under surroundings that stand still. A half turn about +z lights the back of a subject")]
    public SceneLighting Turned(Quaternion turn) {
        Matrix4x4 frame = Matrix4x4.CreateFromQuaternion(turn);
        return this with {
            Lamps = Lamps.Map(lamp => lamp with { Lamp = lamp.Lamp.Placed(frame) }).Strict(),
            Masks = Masks.Map(mask => mask with { Mask = mask.Mask.Placed(frame) }).Strict(),
        };
    }

    // --- [SETUPS]

    [Description("Light a scene under the sky at the camera with the discs as separate lamps. Keep the map until drawing ends")]
    public static IO<T> Under<T>(Sky sky, MetalRenderer renderer, EffectContext context, Func<SceneLighting, IO<T>> draw, int side = 512)
        => (from lamps in sky.Lamps(renderer, context)
            from light in sky.Radiance(renderer, context, side)
            from map in use(() => light.Map)
            from result in draw(new SceneLighting(new SceneSurroundings.Radiance(map, light.Turn), lamps.Map(static lamp => new SceneLamp(lamp)).Strict()) { White = sky.White })
            select result).Bracket();

    [Description("A named setup around a subject one meter across that stands on +z and faces -y, under the sky or in the room it states. A white card that faces the key sends back a radiance of 1. Its cards hold light back, and what a pale one returns is left out")]
    public static SceneLighting Of(LightingSetup setup) => Of(setup.Placed(Matrix4x4.Create(0.5f * Vector4.UnitX, 0.5f * Vector4.UnitZ, -0.5f * Vector4.UnitY, Vector4.UnitW)));

    [Description("A setup where it stands in a scene")]
    public static SceneLighting Of(PlacedSetup placed)
        => new(new SceneSurroundings.Backdrop(placed.Surroundings), placed.Lamps.Map(static standing => new SceneLamp(standing.Lamp) {
            Emitter = standing.Body.Map(static body => new LampEmitter { Spectrum = LampSpectrum.Thermal, Temperature = body }),
        }).Strict()) {
            Masks = placed.Cards.Map(static card => (SceneMask)card).Strict(),
            White = UnitsNet.Luminance.FromCandelasPerSquareMeter((double)placed.Illuminance.Lux / double.Pi),
        };
}

internal sealed unsafe class NativeLighting : IDisposable {
    private delegate Fin<T> RigCall<T>(material_light_sources* rig);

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
        => Pictured(renderer, rig, HashMap<Picture, TextureLease>())
            .Bind(pictures => IO.lift(() => Stated(rig, pictures, stated => library.Created((native, error) => {
                material_lighting* made = null;
                return (MetalMaterials.Interface->lighting_create(native, stated, &made, error), (nint)made);
            }, nameof(SceneLighting), made => new NativeLighting(library, renderer, made, rig, pictures))))).BracketFail();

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

    [Description("A picture in linear light, or its numbers as they stand for a sheet of positions")]
    internal static IO<TextureLease> Leased(MetalRenderer renderer, Picture picture, bool positions = false) {
        return picture switch {
            Picture.Image { Source: PixelSource.Held { Resource: TextureLease lease, Content.Encoding: var encoding } } when positions || encoding.ForAll(static stated => stated == ColorEncoding.LinearSrgb)
                => IO.lift(() => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape))),
            Picture.Image { Source: PixelSource.Frame { Data: var frame } } => Filled(frame),
            _ => renderer.Rendered(picture).Bind(Filled),
        };

        IO<TextureLease> Filled(PixelFrame frame) => IO.lift(() => positions
            ? renderer.Textures.Leased(new TextureShape(frame.Size, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), frame.View.Span)
            : renderer.Textures.Leased(frame, frame.Content.Encoding.Map(static _ => ColorEncoding.LinearSrgb)));
    }

    private static Fin<T> Stated<T>(SceneLighting rig, HashMap<Picture, TextureLease> pictures, RigCall<T> call) {
        using PinnedMemory pins = new();
        Seq<LampEmitter> spectra = rig.Lamps.Choose(static lamp => lamp.Emitter).Distinct().Strict();
        HashMap<LampEmitter, uint> places = toHashMap(spectra.Map(static (spectrum, at) => (spectrum, (uint)at + 1u)));
        shading_lamp[] emitters = [.. spectra.Map(static spectrum => spectrum.Parameters)];
        return (from lamps in rig.Lamps.Traverse(Lamp).As()
                from masks in rig.Masks.Traverse(mask => Bound(mask.Picture).Map(picture => mask.Mask.Parameters() with { picture = picture })).As()
                from light in Map(rig.Surroundings)
                from reflection in rig.Reflection.Traverse(Map).As()
                from background in rig.Background.Traverse(Map).As()
                select new material_light_sources {
                    panorama = light.panorama, radiance = light.radiance, backdrop = light.backdrop, turn = light.turn,
                    sun = rig.Surroundings is SceneSurroundings.Panorama panorama ? panorama.Sun : 0f,
                    reflection = reflection.IfNone(default(material_surroundings)),
                    background = background.IfNone(default(material_surroundings)),
                    lights = new() { first = pins.Of<shading_light>(lamps.ToArray()), count = (uint)lamps.Count },
                    masks = new() { first = pins.Of<shading_light_mask>(masks.ToArray()), count = (uint)masks.Count },
                    emitters = new() { first = pins.Of<shading_lamp>(emitters), count = (uint)emitters.Length },
                    gain = rig.Gain, size = rig.Unit.Map(static unit => (float)unit.Meters).IfNone(0f), side = rig.Side.IfNone(0u), filtered_side = rig.FilteredSide.IfNone(0u),
                }).Bind(shared => call(pins.Of<material_light_sources>(new[] { shared })));

        Fin<material_surroundings> Map(SceneSurroundings scene) => scene switch {
            SceneSurroundings.Backdrop backdrop => new material_surroundings { backdrop = backdrop.Light.Parameters(), gain = rig.Gain, enabled = 1 },
            SceneSurroundings.Radiance sky => Handle(sky.Map).Map(address => new material_surroundings { radiance = (void*)address, turn = sky.Turn, gain = rig.Gain, enabled = 1 }),
            SceneSurroundings.Panorama map => Handle(map.Map).Map(address => new material_surroundings { panorama = (void*)address, turn = map.Turn, gain = rig.Gain, enabled = 1 }),
        };

        Fin<shading_light> Lamp(SceneLamp lamp)
            => from picture in Bound(lamp.Picture)
               from profile in Bound(lamp.Profile)
               select lamp.Lamp.Parameters() with { picture = picture, profile = profile, emitter = lamp.Emitter.Bind(places.Find).IfNone(0u) };

        Fin<shading_texture_picture> Bound(Option<Picture> picture)
            => picture.Traverse(Handle).As().Map(address => new shading_texture_picture { handle = (ulong)address.IfNone(0) });

        Fin<nint> Handle(Picture picture) => pictures.Find(picture).ToFin(Fault.Of(MetalReason.Missing, picture)).Map(static lease => (nint)lease.Texture.Handle);
    }

    // --- [READING]

    internal (shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered) Environment
        => Native.Retained(static address => {
            void* radiance = null;
            void* filtered = null;
            shading_light sun = default;
            shading_light_environment environment = MetalMaterials.Interface->lighting_environment_read((material_lighting*)address, &radiance, &filtered, &sun);
            return (environment, sun, Texture(radiance), Texture(filtered));

            static IMTLTexture Texture(void* native) => Runtime.GetINativeObject<IMTLTexture>((nint)native, owns: false)!;
        });
}
