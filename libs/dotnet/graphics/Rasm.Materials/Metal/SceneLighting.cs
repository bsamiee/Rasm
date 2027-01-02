using System.Numerics;
using System.Runtime.Versioning;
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

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
public sealed record SceneLamp(EffectLamp Lamp) {
    public Option<Picture> Picture { get; init; }
    public Option<Picture> Profile { get; init; }
    public Option<LampEmitter> Emitter { get; init; }

    public static implicit operator SceneLamp(EffectLamp lamp) => new(lamp);
}

[SupportedOSPlatform("macos27.0")]
public sealed record SceneMask(LampMask Mask) {
    public Option<Picture> Picture { get; init; }

    public static implicit operator SceneMask(LampMask mask) => new(mask);
}

[SupportedOSPlatform("macos27.0")]
public closed record SceneSurroundings {
    public sealed record Backdrop(Studio Light) : SceneSurroundings {
        public static Backdrop Even(Vector3 radiance) => new(LightingSetup.Unlit.Room with { Sky = radiance, Ground = 1f });
    }

    public sealed record Radiance : SceneSurroundings {
        internal Picture Map { get; }
        public Quaternion Turn { get; init; }

        public Radiance(TextureLease texture, Quaternion turn) => (Map, Turn) = (Picture.Of(texture, new PixelContent.Values()), turn);
    }

    public sealed record Panorama(Picture Map) : SceneSurroundings {
        public Quaternion Turn { get; init; } = Quaternion.Identity;
        public float Sun { get; init; } = 1f;
    }
}

[SupportedOSPlatform("macos27.0")]
public sealed record SceneLighting(SceneSurroundings Surroundings, params Seq<SceneLamp> Lamps) {
    public static Seq<Preset<SceneLighting>> Presets { get; } = LightingSetup.Presets.Map(static preset => preset.Map(static setup => Of(setup))).Strict();
    public static SceneLighting Photographic { get; } = Of(LightingSetup.Photographic);

    public Seq<SceneMask> Masks { get; init; }
    public Vector3 Gain { get; init; } = Vector3.One;
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(1);
    public Option<UnitsNet.Length> Unit { get; init; }
    public Option<uint> Side { get; init; }
    public Option<uint> FilteredSide { get; init; }
    public Option<SceneSurroundings> Reflection { get; init; }
    public Option<SceneSurroundings> Background { get; init; }

    internal Seq<Picture> Pictures
        => (Lamps.Bind(static lamp => lamp.Picture.ToSeq() + lamp.Profile.ToSeq()) + Masks.Choose(static mask => mask.Picture) + (Seq(Surroundings) + Reflection.ToSeq() + Background.ToSeq()).Bind(static scene => scene switch {
            SceneSurroundings.Panorama panorama => Seq(panorama.Map),
            SceneSurroundings.Radiance sky => Seq(sky.Map),
            SceneSurroundings.Backdrop => Seq<Picture>(),
        })).Distinct().Strict();

    public SceneLighting Turned(Quaternion turn) {
        Matrix4x4 frame = Matrix4x4.CreateFromQuaternion(turn);
        Quaternion inverse = turn == default ? Quaternion.Identity : Quaternion.Inverse(turn);
        return this with {
            Surroundings = Moved(Surroundings),
            Reflection = Reflection.Map(Moved),
            Background = Background.Map(Moved),
            Lamps = Lamps.Map(lamp => lamp with { Lamp = lamp.Lamp.Placed(frame) }).Strict(),
            Masks = Masks.Map(mask => mask with { Mask = mask.Mask.Placed(frame) }).Strict(),
        };

        Quaternion Mapped(Quaternion held) => held == default ? inverse : Quaternion.Concatenate(inverse, held);

        SceneSurroundings Moved(SceneSurroundings held) => held switch {
            SceneSurroundings.Panorama image => image with { Turn = Mapped(image.Turn) },
            SceneSurroundings.Radiance sky => sky with { Turn = Mapped(sky.Turn) },
            SceneSurroundings.Backdrop => held,
        };
    }

    public static IO<T> Under<T>(Sky sky, MetalRenderer renderer, EffectContext context, Func<SceneLighting, IO<T>> draw, int side = 512)
        => (from lamps in sky.Lamps(renderer, context)
            from light in sky.Radiance(renderer, context, side)
            from map in use(() => light.Map)
            from result in draw(new SceneLighting(new SceneSurroundings.Radiance(map, light.Turn), lamps.Map(static lamp => new SceneLamp(lamp)).Strict()) { White = sky.White })
            select result).Bracket();

    public static SceneLighting Of(LightingSetup setup) => Of(setup.Placed(Matrix4x4.Create(0.5f * Vector4.UnitX, 0.5f * Vector4.UnitZ, -0.5f * Vector4.UnitY, Vector4.UnitW)));

    public static SceneLighting Of(PlacedSetup placed)
        => new(new SceneSurroundings.Backdrop(placed.Surroundings), placed.Lamps.Map(static standing => new SceneLamp(standing.Lamp) {
            Emitter = standing.Body.Map(static body => new LampEmitter { Spectrum = LampSpectrum.Thermal, Temperature = body }),
        }).Strict()) {
            Masks = placed.Cards.Map(static card => (SceneMask)card).Strict(),
            White = UnitsNet.Luminance.FromCandelasPerSquareMeter((double)placed.Illuminance.Lux / double.Pi),
        };
}

[SupportedOSPlatform("macos27.0")]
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
            _ = _pictures.Values.Iter(static lease => lease.Dispose());
        }, library.Native);
    }

    internal Fin<(shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered)> Environment
        => Native.Retained<Fin<(shading_light_environment, shading_light, IMTLTexture, IMTLTexture)>>(static address => {
            void* radiance = null;
            void* filtered = null;
            shading_light sun = default;
            shading_light_environment environment = MetalMaterials.Interface->lighting_environment_read((material_lighting*)address, &radiance, &filtered, &sun);
            return (Texture(radiance), Texture(filtered)) switch {
                ( { } sky, { } blurred) => (environment, sun, sky, blurred),
                _ => Fault.Of(MetalReason.Missing, nameof(IMTLTexture)),
            };

            static IMTLTexture? Texture(void* native) => Runtime.GetINativeObject<IMTLTexture>((nint)native, owns: false);
        });

    internal static IO<NativeLighting> Of(MetalMaterials library, MetalRenderer renderer, SceneLighting rig)
        => SceneStream.Kept(None, rig.Pictures, picture => Leased(renderer, picture))
            .Bind(pictures => IO.lift(() => Stated(rig, pictures, stated => library.Created<material_lighting, NativeLighting>(
                (native, made, error) => MetalMaterials.Interface->lighting_create(native, stated, made, error), nameof(SceneLighting),
                made => new NativeLighting(library, renderer, made, rig, pictures))))).BracketFail();

    internal IO<Unit> Edited(SceneLighting rig)
        => rig == _rig ? unitIO
            : SceneStream.Kept(Some(_pictures), rig.Pictures, picture => Leased(_renderer, picture))
                .Bind(pictures => IO.lift(() => Stated(rig, pictures, stated => Native.Retained(address => _library.Called((_, error) =>
                    (MetalMaterials.Interface->lighting_edit((material_lighting*)address, stated, error), unit), nameof(SceneLighting)).Map(_ => {
                        ignore(_pictures.Filter((picture, _) => !pictures.ContainsKey(picture)).Values.Iter(static lease => lease.Dispose()));
                        return ignore((_rig, _pictures) = (rig, pictures));
                    }))))).BracketFail();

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
        material_surroundings around = new() { gain = rig.Gain, enabled = 1 };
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
                }).Bind(shared => call(pins.Of<material_light_sources>(shared)));

        Fin<material_surroundings> Map(SceneSurroundings scene) => scene switch {
            SceneSurroundings.Backdrop backdrop => around with { backdrop = backdrop.Light.Parameters() },
            SceneSurroundings.Radiance sky => Handle(sky.Map).Map(address => around with { radiance = (void*)address, turn = sky.Turn }),
            SceneSurroundings.Panorama map => Handle(map.Map).Map(address => around with { panorama = (void*)address, turn = map.Turn }),
        };

        Fin<shading_light> Lamp(SceneLamp lamp)
            => from picture in Bound(lamp.Picture)
               from profile in Bound(lamp.Profile)
               select lamp.Lamp.Parameters() with { picture = picture, profile = profile, emitter = lamp.Emitter.Bind(places.Find).IfNone(0u) };

        Fin<shading_texture_picture> Bound(Option<Picture> picture)
            => picture.Traverse(Handle).As().Map(address => new shading_texture_picture { handle = (ulong)address.IfNone(0) });

        Fin<nint> Handle(Picture picture) => pictures.Find(picture).ToFin(Fault.Of(MetalReason.Missing, picture)).Map(static lease => (nint)lease.Texture.Handle);
    }

    internal Unit Detached() => _pictures.Values.Iter(static lease => ignore(lease.Detached()));

    public void Dispose() => Native.Dispose();
}
