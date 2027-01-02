using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Volumes;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [AIR]

public sealed partial record SkyMatter {
    public SkyMatter Fading(UnitsNet.Length distance) => this with { Extinction = UnitsNet.ReciprocalLength.FromInverseMeters(-double.Log(0.02d) / distance.Meters) };
}

public sealed partial record SkyAir {
    public SkyAir With(params Seq<SkyMatter> matter) => this with { Matter = Matter + matter };

    public SkyAir Hazed(double share)
        => this with { Matter = Matter.Map(matter => matter.Datum is SkyDatum.Ground ? matter with { Extinction = matter.Extinction * share } : matter).Strict() };
}

// --- [LIGHTS]

public sealed record SkyLight(
    Vector3 Direction) : IDomains<SkyLight> {
    public static Seq<DomainRule<SkyLight>> Domains { get; } = [
        DomainRule.Of(static (SkyLight state) => state.Face, static _ => EffectFiles.Picture),
    ];

    public Option<string> Face { get; init; }
    public SkyBody Body { get; init; } = SkyBody.Sun;
    public Option<Vector3> Lit { get; init; }
    public Vector3 North { get; init; } = Vector3.UnitZ;
}

public sealed record SkyStar(
    Vector3 Direction,
    float Magnitude,
    UnitsNet.Temperature Temperature);

public sealed partial record SkyNight : IDomains<SkyNight> {
    public static Seq<DomainRule<SkyNight>> Domains { get; } = [
        DomainRule.Of(static (SkyNight state) => state.Galaxy, static _ => EffectFiles.Picture),
    ];

    public Quaternion Turn { get; init; } = Quaternion.Identity;
    public Seq<SkyStar> Catalog { get; init; }
    public Option<string> Galaxy { get; init; }
}

// --- [CLOUDS]

public sealed partial record CloudDeck : IDomains<CloudDeck> {
    public static Seq<DomainRule<CloudDeck>> Domains { get; } = [
        DomainRule.Of(static (CloudDeck deck) => deck.WorldMap, static _ => EffectFiles.Picture),
    ];

    public Option<string> WorldMap { get; init; }

    public Option<uint> Grid => Body is CloudVolume { Grid: var number } ? Some(number) : None;

    internal bool Moves
        => Grid.IsSome || WindX != UnitsNet.Speed.Zero || WindZ != UnitsNet.Speed.Zero || Edge.Boiling > UnitsNet.Speed.Zero || Life.Growing > NodaTime.Duration.Zero || Life.Lasting > NodaTime.Duration.Zero;
}

public sealed record CloudFields {
    public bool Geographic { get; init; }

    [Range(16, 4096)] public int Cells { get; init; } = 512;

    public Option<Field> BaseHeight { get; init; }
    public Option<Field> Depth { get; init; }
    public Option<Field> Coverage { get; init; }
    public Option<Field> Water { get; init; }
    public Option<Field> Refinement { get; init; }
}

// --- [SKY]

public sealed record Sky : IEffect<Sky> {
    private static readonly Matrix4x4 s_middle = new(0f, -1f, 0f, 0f, 0f, 0f, 1f, 0f, -1f, 0f, 0f, 0f, 0f, 0f, 0f, 1f);

    public static Sky Default { get; } = new();
    public static Sky Overcast { get; } = new() { Air = SkyAir.Earth.Hazed(3d), Clouds = [CloudDeck.Stratus] };
    public static Sky Fair { get; } = new() { Clouds = [CloudDeck.Humilis] };
    public static Sky Towering { get; } = new() { Clouds = [CloudDeck.Congestus] };
    public static Sky Thunderstorm { get; } = new() { Clouds = [CloudDeck.Capillatus] };
    public static Sky Evening { get; } = new() { Lights = [new(new Vector3(-0.94f, 0.33f, 0.07f))], Air = SkyAir.Earth.Hazed(1.6d), Clouds = [CloudDeck.Altocumulus] };
    public static Sky Foggy { get; } = new() { Air = SkyAir.Earth.With(SkyMatter.Fog) };
    public static Sky Dusty { get; } = new() { Air = SkyAir.Earth.With(SkyMatter.Dust) };
    public static Sky Starlit { get; } = new() { Lights = [], Night = SkyNight.Clear, White = UnitsNet.Luminance.FromCandelasPerSquareMeter(1.25e-3d) };
    public static Sky PolarNight { get; } = Starlit with { Aurora = Skies.Aurora.Default, White = UnitsNet.Luminance.FromCandelasPerSquareMeter(0.03d) };

    public SkyAir Air { get; init; } = SkyAir.Earth;
    public Seq<SkyLight> Lights { get; init; } = [new(new Vector3(-0.45f, -0.55f, 0.7f))];
    public bool Discs { get; init; } = true;
    public Seq<SkyTown> Towns { get; init; }
    public Option<SkyNight> Night { get; init; }
    public Option<Aurora> Aurora { get; init; }
    public Seq<CloudDeck> Clouds { get; init; }
    public bool Shades { get; init; } = true;
    public Option<int> ShadowCaster { get; init; }
    public UnitsNet.Length ShadowBias { get; init; }
    public Seq<EffectLamp> Lamps { get; init; }
    public Option<CloudDrawing> Drawing { get; init; }

    [Range(1e-9d, double.PositiveInfinity)]
    [Usual(1e-3d, 1e5d)]
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(78_740d);

    public bool Distance { get; init; } = true;

    [Range(1, 256)]
    [Usual(16d, 48d)]
    public int Samples { get; init; } = 32;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Seq<string> Maps => Clouds.Choose(static deck => deck.WorldMap).Distinct().Strict();
    private Seq<Option<string>> Faces => Discs ? Lights.Map(static light => light.Face) : [];

    public EffectNeeds Needs
        => new EffectNeeds {
            Guides = Distance ? [PlaneRole.Depth] : [], OptionalGuides = Distance ? [] : [PlaneRole.Depth],
            Images = Maps + Faces.Somes() + Night.Bind(static night => night.Galaxy).ToSeq() + Aurora.Bind(static aurora => aurora.Current).ToSeq().Bind(static current => current.Picture.Cons(current.Energy.ToSeq())),
        }
            + (Clouds.Exists(static deck => deck.Moves) || Night.Exists(static night => night.Twinkle > 0f) || Aurora.Exists(static aurora => aurora.Moves) ? Clock.Needs : EffectNeeds.None);

    private Option<(int Lamp, SceneSight Sight)> Shadow
        => ShadowCaster.Filter(static number => number > 0).Bind(number => Lights.At(number - 1).Map(light => (number - 1, new SceneSight(new Vector4(light.Direction, 0f)) { Clear = true })));

    public Seq<SceneSight> Sights(EffectContext context) => Shadow.Map(static shadow => shadow.Sight).ToSeq();

    public Fin<Picture> Panorama(EffectContext context)
        => from shape in Fault.Unless(context.Extent.Width == 2 * context.Extent.Height, ImagingReason.Range, context.Extent)
           from seen in Seen(context with { Camera = Some(new Camera(s_middle, new LensProjection.Equirectangular(context.Extent), None)) })
           select context.Generated(seen).Converted(ColorEncoding.LinearSrgb, context.Encoding);

    public Fin<Picture> Sunlight(EffectContext context, UnitsNet.Length level = default) => Lighting(context).Map(seen => context.Sunlight(seen, level));

    public EffectContext After(float mix, EffectContext context)
        => Shades && mix > 0f && (!Clouds.IsEmpty || Shadow.Exists(shadow => context.Sights.ContainsKey(shadow.Sight)))
            ? context with { Above = Lighting(context).ToOption() } : context;

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from place in Distance ? Some(new EffectReach(0)) : Coverage.Sky.Reach(context)
           from seen in Seen(context).ToOption()
           from reach in reads(Distance ? seen with { Scene = Some<Picture>(new Picture.Frame()), Depth = context.Guide(PlaneRole.Depth) } : seen).ToOption()
           select reach | place;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Picture Behind(SkyView view) => context.Generated(view).Converted(ColorEncoding.LinearSrgb, context.Encoding);

        return Seen(context).Bind(seen => Distance
            ? context.Required(PlaneRole.Depth).Map(depth => Behind(seen with { Scene = Some(input.Converted(context.Encoding, ColorEncoding.LinearSrgb)), Depth = Some(depth) }))
            : Coverage.Sky.Masks(input, context).Map(open => BlendingMode.Normal.Mixed(input, Behind(seen).Opaque, 1f, open).IfNone(input)))
            .Map(static picture => Some<EffectResult>(picture));
    }

    public Fin<SkyView> Lighting(EffectContext context) {
        CloudDrawing drawing = Drawing.IfNone(context.Live ? CloudDrawing.Live : CloudDrawing.Still);
        Seq<uint> numbers = Clouds.Choose(static deck => deck.Grid).Distinct().Strict();
        return from camera in context.View
               from maps in Maps.Traverse(path => context.Image(path).Map(frame => (Path: path, Map: Picture.Of(frame, ColorEncoding.LinearSrgb)))).As()
               from grids in numbers.Traverse(number =>
                   from found in Fault.Unless(number >= 1u && number <= context.Supply.Volumes.Count, ImagingReason.Missing, (nameof(CloudVolume), number))
                   select context.Supply.Volumes[(int)number - 1]).As()
               let slots = toHashMap(numbers.Map(static (number, index) => (number, (uint)index + 1u)))
               let decks = Clouds.Map(deck => deck.Body is CloudVolume volume ? deck with { Body = volume with { Grid = slots[volume.Grid] } } : deck).Strict()
               let instant = Clock.At(context)
               select new SkyView(this with { Night = None, Aurora = None, Clouds = decks },
                   context.Live && context.Time.IsSome ? drawing : drawing with { HalfLife = NodaTime.Duration.Zero }, camera, instant.Held.TotalSeconds, context.Stream) {
                   Frame = Clock.Hold.IsSome ? instant.Period : uint.CreateTruncating(PictureSequence.At(instant.Time, context.Rate)),
                   Shade = Shadow.Bind(shadow => context.Sights.Find(shadow.Sight).Map(view => (shadow.Lamp, view.Camera, view.Depth))),
                   CloudGrids = grids, CloudMaps = maps,
               };
    }

    public Fin<SkyView> Seen(EffectContext context) {
        Option<AuroraCurrent> current = Aurora.Bind(static aurora => aurora.Current);
        return (Lighting(context), Faces.Traverse(Pictured).As(), Pictured(Night.Bind(static night => night.Galaxy)), Pictured(current.Map(static held => held.Picture)), Pictured(current.Bind(static held => held.Energy)))
            .Apply((view, faces, galaxy, electrons, energy) => view with { Settings = view.Settings with { Night = Night, Aurora = Aurora }, Faces = faces, Galaxy = galaxy, Electrons = electrons, Energy = energy }).As();

        Fin<Option<Picture>> Pictured(Option<string> path) => path.Traverse(file => context.Image(file).Map(static frame => Picture.Of(frame, ColorEncoding.LinearSrgb))).As();
    }
}

public sealed record SkyView(Sky Settings, CloudDrawing Drawing, Camera Camera, double Time, uint Stream) : PictureGenerator {
    public uint Frame { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<(int Lamp, Camera Camera, Picture Depth)> Shade { get; init; }
    public Seq<Option<Picture>> Faces { get; init; }
    public Option<Picture> Galaxy { get; init; }
    public Option<Picture> Electrons { get; init; }
    public Option<Picture> Energy { get; init; }
    public Seq<(string Path, Picture Map)> CloudMaps { get; init; }
    public Seq<VolumeGrid> CloudGrids { get; init; }
    public Seq<CloudFields> Fields { get; init; }
}

public sealed record Sunlight(SkyView Above, UnitsNet.Length Level) : PictureGenerator;
