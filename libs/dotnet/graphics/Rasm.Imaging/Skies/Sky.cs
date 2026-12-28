using System.ComponentModel;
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
    [Description("Same matter, through which a dark hill fades from sight at a distance")]
    public SkyMatter Fading(UnitsNet.Length distance) => this with { Extinction = UnitsNet.ReciprocalLength.FromInverseMeters(-double.Log(0.02d) / distance.Meters) };
}

public sealed partial record SkyAir {
    [Description("Same air with more matter in it, as fog, dust, smoke or ash. It holds up to eight kinds")]
    public SkyAir With(params Seq<SkyMatter> matter) => this with { Matter = Matter + matter };

    [Description("Same air with a share of the haze that lies over the ground")]
    public SkyAir Hazed(double share)
        => this with { Matter = Matter.Map(matter => matter.Datum is SkyDatum.Ground ? matter with { Extinction = matter.Extinction * share } : matter).Strict() };
}

// --- [LIGHTS]

[Description("A sun, a moon or another body, whose light the air spreads")]
public sealed record SkyLight(
    [property: Description("Direction toward it in the world")] Vector3 Direction) : IDomains<SkyLight> {
    public static Seq<DomainRule<SkyLight>> Domains { get; } = [
        DomainRule.Of(static (SkyLight state) => state.Face, static _ => EffectFiles.Picture),
    ];

    public SkyBody Body { get; init; } = SkyBody.Sun;

    [Description("Direction in the world from it toward the light it sends back, as from the moon toward the sun. None for a body that shines itself")]
    public Option<Vector3> Lit { get; init; }

    [Description("Direction of its north pole in the world, which turns the picture of its disc")]
    public Vector3 North { get; init; } = Vector3.UnitZ;

    [Description("Picture of its disc from the front with north up, as a factor on its light")]
    public Option<string> Face { get; init; }
}

[Description("A star of a catalog")]
public sealed record SkyStar(
    [property: Description("Direction toward it at the equator and equinox of 2000. The first axis points to that equinox and the third to the north pole")] Vector3 Direction,
    [property: Description("Brightness to the eye above the air. A star 2.5 less is ten times brighter")] float Magnitude,
    [property: Description("Temperature of its face, which gives its color")] UnitsNet.Temperature Temperature);

public sealed partial record SkyNight : IDomains<SkyNight> {
    public static Seq<DomainRule<SkyNight>> Domains { get; } = [
        DomainRule.Of(static (SkyNight state) => state.Galaxy, static _ => EffectFiles.Picture),
    ];

    [Description("Turn of the stars from the equator and equinox of 2000 into the world")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    [Description("Stars to draw. Without any they are drawn at random down to the faintest")]
    public Seq<SkyStar> Catalog { get; init; }

    [Description("Picture of the Milky Way over the whole sphere, its center in the middle and longitude growing to the left, as a factor on its light. Without one the band is smooth")]
    public Option<string> Galaxy { get; init; }
}

// --- [CLOUDS]

public sealed partial record CloudDeck : IDomains<CloudDeck> {
    public static Seq<DomainRule<CloudDeck>> Domains { get; } = [
        DomainRule.Of(static (CloudDeck deck) => deck.WorldMap, static _ => EffectFiles.Picture),
    ];

    [Description("Equirectangular picture over the planet. Red multiplies coverage, Greenwich at the middle, north at the top")]
    public Option<string> WorldMap { get; init; }

    [Description("Number of the volume it is read from, which stands upright in the sky as it does in a scene. One that lies on its side is refused. A temperature counts from that of the air")]
    public Option<uint> Grid => Body is CloudVolume { Grid: var number } ? Some(number) : None;

    internal bool Moves
        => Grid.IsSome || WindX != UnitsNet.Speed.Zero || WindZ != UnitsNet.Speed.Zero || Edge.Boiling > UnitsNet.Speed.Zero || Life.Growing > NodaTime.Duration.Zero || Life.Lasting > NodaTime.Duration.Zero;
}

[Description("How a deck varies over the ground. Each number left out comes from the deck")]
public sealed record CloudFields {
    [Description("Read longitude and latitude from 0 to 1 east and south across the globe. Otherwise read x and z in meters, even under a world map")]
    public bool Geographic { get; init; }

    [Description("Samples along each side of the field, closest together near the eye")]
    [Range(16, 4096)] public int Cells { get; init; } = 512;

    [Description("Height of the cloud base in meters")] public Option<Field> BaseHeight { get; init; }
    [Description("Height above the base in meters")] public Option<Field> Depth { get; init; }
    [Description("Share of the sky covered, before the world map")] public Option<Field> Coverage { get; init; }
    [Description("Water and ice in kilograms per cubic meter")] public Option<Field> Water { get; init; }
    [Description("Share of fine detail in the edges")] public Option<Field> Refinement { get; init; }
}

// --- [SKY]

[Description("Air, suns, moons, towns, clouds and stars around a scene in meters. Towns and decks of cloud lie along x and z of the ground, where x is that of the world and z runs against its second axis")]
public sealed record Sky : IEffect<Sky> {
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

    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);
    private static readonly Matrix4x4 s_middle = new(0f, -1f, 0f, 0f, 0f, 0f, 1f, 0f, -1f, 0f, 0f, 0f, 0f, 0f, 0f, 1f);

    public SkyAir Air { get; init; } = SkyAir.Earth;

    [Description("Suns, moons and other bodies")]
    [MaxLength(4)]
    public Seq<SkyLight> Lights { get; init; } = [new(new Vector3(-0.45f, -0.55f, 0.7f))];

    [Description("Draws the suns and moons themselves. Without them the picture and the lamps of one sky light a scene once")]
    public bool Discs { get; init; } = true;

    [Description("Towns whose light the air takes up")]
    [MaxLength(4)]
    public Seq<SkyTown> Towns { get; init; }

    [Description("Stars and the light between them, drawn while no sun is up")]
    public Option<SkyNight> Night { get; init; }

    [Description("Curtains of light high above, which the glow of the sky outshines by day")]
    public Option<Aurora> Aurora { get; init; }

    [Description("Decks of cloud, in any order")]
    [MaxLength(8)]
    public Seq<CloudDeck> Clouds { get; init; }

    [Description("Lets clouds and the scene shade the water and wet ground of the effects that follow. The strongest light is their sun or moon")]
    public bool Shades { get; init; } = true;

    [Description("Number of the sun or moon from which to draw the scene, counted from 1. Hills and buildings cut shafts through its light. Omit for clouds alone")]
    public Option<int> ShadowCaster { get; init; }

    [Description("Distance behind a surface at which its shadow begins")]
    public UnitsNet.Length ShadowBias { get; init; }

    [Description("Lamps within the clouds or beside them, which light the clouds alone. Those of a bolt let a strike glow from within")]
    [MaxLength(16)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Description("Care the clouds are drawn with. Without any a finished picture holds them still and fine, and a view draws them live")]
    public Option<CloudDrawing> Drawing { get; init; }

    [Description("Light the picture shows as 1")]
    [Range(1e-9d, double.PositiveInfinity)]
    [Usual(1e-3d, 1e5d)]
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(78_740d);

    [Description("Draws the air between the camera and the scene")]
    public bool Distance { get; init; } = true;

    [Description("Steps along a ray through the air")]
    [Range(1, 256)]
    [Usual(16d, 48d)]
    public int Samples { get; init; } = 32;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Seq<string> Maps => Clouds.Choose(static deck => deck.WorldMap).Distinct().Strict();

    private Seq<Option<string>> Faces => Discs ? Lights.Map(static light => light.Face) : [];

    public EffectNeeds Needs
        => new EffectNeeds { Guides = [PlaneRole.Depth], Images = Maps + Faces.Somes() + Night.Bind(static night => night.Galaxy).ToSeq() + Aurora.Bind(static aurora => aurora.Current).ToSeq().Bind(static current => current.Picture.Cons(current.Energy.ToSeq())) }
            + (Clouds.Exists(static deck => deck.Moves) || Night.Exists(static night => night.Twinkle > 0f) || Aurora.Exists(static aurora => aurora.Moves) ? Clock.Needs : EffectNeeds.None);

    private Option<(int Lamp, SceneSight Sight)> Shadow
        => ShadowCaster.Filter(static number => number > 0).Bind(number => Lights.At(number - 1).Map(light => (number - 1, new SceneSight(new Vector4(light.Direction, 0f)) { Clear = true })));

    public Seq<SceneSight> Sights(EffectContext context) => Shadow.Map(static shadow => shadow.Sight).ToSeq();

    [Description("Light from every direction, clouds included, for lighting a scene. Equirectangular, with the world's first axis in the middle and the second to its left")]
    public Fin<Picture> Panorama(EffectContext context)
        => from shape in Fault.Unless(context.Extent.Width == 2 * context.Extent.Height, ImagingReason.Range, context.Extent)
           from seen in Seen(context with { Camera = Some(new Camera(s_middle, new LensProjection.Equirectangular(context.Extent), None)) })
           select context.Generated(seen).Converted(s_light, context.Encoding);

    [Description("Share of the strongest sun or moon that reaches each surface, open water or ground. Alpha holds rainfall in millimeters an hour")]
    public Fin<Picture> Sunlight(EffectContext context, UnitsNet.Length level = default) => Lighting(context).Map(seen => context.Sunlight(seen, level));

    public EffectContext After(float mix, EffectContext context)
        => Shades && mix > 0f && (!Clouds.IsEmpty || Shadow.Exists(shadow => context.Sights.ContainsKey(shadow.Sight)))
            ? context with { Above = Lighting(context).ToOption() } : context;

    [Description("Air and clouds lie along the ray of each pixel, so a window reads its own pixels and those a smaller drawing of the clouds is laid back from")]
    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from place in Distance ? Some(new EffectReach(0)) : Coverage.Sky.Reach(context)
           from seen in Seen(context).ToOption()
           from reach in reads(Distance ? seen with { Scene = Some<Picture>(new Picture.Frame()), Depth = context.Guide(PlaneRole.Depth) } : seen).ToOption()
           select reach | place;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from seen in Seen(context)
           from depth in context.Required(PlaneRole.Depth)
           from open in Coverage.Sky.Masks(input, context)
           let behind = context.Generated(Distance ? seen with { Scene = Some(input.Converted(context.Encoding, s_light)), Depth = Some(depth) } : seen).Converted(s_light, context.Encoding)
           select Some<EffectResult>(Distance ? behind : BlendingMode.Normal.Mixed(input, behind.Opaque, 1f, open).IfNone(input));

    [Description("Air, clouds and shadows at the camera and time of the picture, without the pictures of the discs or night sky")]
    public Fin<SkyView> Lighting(EffectContext context) {
        CloudDrawing drawing = Drawing.IfNone(context.Live ? CloudDrawing.Live : CloudDrawing.Still);
        Seq<uint> numbers = Clouds.Choose(static deck => deck.Grid).Distinct().Strict();
        return from camera in context.View
               from maps in Maps.Traverse(path => context.Image(path).Map(frame => (Path: path, Map: Picture.Of(frame, s_light)))).As()
               from grids in numbers.Traverse(number =>
                   from found in Fault.Unless(number >= 1u && number <= context.Supply.Volumes.Count, ImagingReason.Missing, (nameof(CloudVolume), number))
                   let grid = context.Supply.Volumes[(int)number - 1]
                   from upright in Fault.Unless(grid is { Reading.weight: 0u, Up: { Y: > 0.999f } or { Z: > 0.999f } }, ImagingReason.Unsupported, (nameof(CloudVolume), number))
                   select grid).As()
               let slots = toHashMap(numbers.Map(static (number, index) => (number, (uint)index + 1u)))
               let decks = Clouds.Map(deck => deck.Body is CloudVolume volume ? deck with { Body = volume with { Grid = slots[volume.Grid] } } : deck).Strict()
               select new SkyView(this with { Night = None, Aurora = None, Clouds = decks },
                   context.Live && context.Time.IsSome ? drawing : drawing with { HalfLife = NodaTime.Duration.Zero }, camera, Clock.At(context).Time.TotalSeconds, context.Stream) {
                   Shade = Shadow.Bind(shadow => context.Sights.Find(shadow.Sight).Map(view => (shadow.Lamp, view.Camera, view.Depth))),
                   CloudGrids = grids, CloudMaps = maps,
               };
    }

    [Description("The sky at this time and camera, with its cloud volumes, night and pictures resolved")]
    public Fin<SkyView> Seen(EffectContext context) {
        Option<AuroraCurrent> current = Aurora.Bind(static aurora => aurora.Current);
        return (Lighting(context), Faces.Traverse(Pictured).As(), Pictured(Night.Bind(static night => night.Galaxy)), Pictured(current.Map(static held => held.Picture)), Pictured(current.Bind(static held => held.Energy)))
            .Apply((view, faces, galaxy, electrons, energy) => view with { Settings = view.Settings with { Night = Night, Aurora = Aurora }, Faces = faces, Galaxy = galaxy, Electrons = electrons, Energy = energy }).As();

        Fin<Option<Picture>> Pictured(Option<string> path) => path.Traverse(file => context.Image(file).Map(static frame => Picture.Of(frame, s_light))).As();
    }
}

[Description("A sky from a camera in the world, or a scene seen through its air and before it. Linear Rec.709")]
public sealed record SkyView(Sky Settings, CloudDrawing Drawing, Camera Camera, double Time, uint Stream) : PictureGenerator {
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    [Description("Depth drawn from a sun or moon, its camera and the index of the body counted from 0")]
    public Option<(int Lamp, Camera Camera, Picture Depth)> Shade { get; init; }
    public Seq<Option<Picture>> Faces { get; init; }
    public Option<Picture> Galaxy { get; init; }
    [Description("Share of the electrons of an aurora over its current, in red")] public Option<Picture> Electrons { get; init; }
    [Description("Share of their energy there, in red")] public Option<Picture> Energy { get; init; }
    public Seq<(string Path, Picture Map)> CloudMaps { get; init; }
    public Seq<VolumeGrid> CloudGrids { get; init; }
    [Description("Fields in deck order. Later decks without a row use their own numbers")]
    public Seq<CloudFields> Fields { get; init; }
}

[Description("Share of the strongest sun or moon that reaches each surface, open water or ground. Alpha holds rainfall in millimeters an hour")]
public sealed record Sunlight(SkyView Above, UnitsNet.Length Level) : PictureGenerator;
