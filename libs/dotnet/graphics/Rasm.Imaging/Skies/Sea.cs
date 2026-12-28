using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Waves of a sea on the graphics card, square tiles that repeat, one for each band of lengths, with what lies on them, as a solver gives them")]
public sealed record SeaRelief(
    [property: Description("Two layers for each band: displacement in meters and shear, then slope and stretch along both axes of the water")] KernelVolume Waves, effect_water_bands Bands) {
    [Description("Age of the foam, a layer for each ring of its region")] public Option<(KernelVolume Ages, effect_water_window Region)> Foam { get; init; }
    [Description("Heights in meters that ride on the waves, one cell deep in a level box of the world, as rings from a hull, a wall or a finger, and the greatest of them, up or down")] public Option<(VolumeGrid Heights, UnitsNet.Length Highest)> Ripples { get; init; }
    [Description("A layer for each band, for what floats on the sea: velocity of the surface in meters a second, then its upward acceleration")] public Option<KernelVolume> Motion { get; init; }
}

[Description("Sea, lake or harbor in a scene in meters, level or raised by a solved sea. It mirrors the scene and its sky, shows the ground through clear water and carries foam. The water lies along x and z of the ground, where x is that of the world and z runs against its second axis")]
public sealed record Sea : IEffect<Sea> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static Sea Default { get; } = new();
    public static Sea Harbor { get; } = new() { Look = WaterLook.Harbor, Wind = Blown(4d, 1.5d), Fetch = UnitsNet.Length.FromKilometers(1.5) };
    public static Sea Peat { get; } = Harbor with { Look = WaterLook.Peat };

    [Description("Color, clearness and foam of the water")]
    public WaterLook Look { get; init; } = WaterLook.Sea;

    [Description("Waves focus light from the first distant lamp above the horizon. For a positive size the center is in world x and y. Zero follows the visible bed or repeats the wave tile without local ripples")]
    public WaterGathering Gathering { get; init; } = WaterGathering.Net;

    [Description("Number of the sea that raises it, among those given with the picture, counted from 1. The water is level without one")]
    public Option<int> Waves { get; init; }

    [Description("Wind a solver raises those waves with, as that of the storm over the same shore")]
    public WeatherWind Wind { get; init; } = Blown(7d, 2.5d);

    [Description("Distance over which that wind has blown")] [Range(1d, double.PositiveInfinity)] [Usual(1e3d, 1e6d)]
    public UnitsNet.Length Fetch { get; init; } = UnitsNet.Length.FromKilometers(200);

    [Description("Height of the still water in the world")]
    public UnitsNet.Length Level { get; init; }

    [Description("Sun, moon and lamps that glitter on it")] [MaxLength(WaterTypes.effect_water_most_lamps)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Description("Steps a ray takes to the waves, and a reflection through the scene. More keep far crests whole")] [Range(1, 128)] [Usual(12d, 48d)]
    public int Steps { get; init; } = 24;

    [Description("Steps a ray takes through the water")] [Range(1, 32)] [Usual(4d, 12d)]
    public int Samples { get; init; } = 8;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => (Waves.IsSome ? Clock.Needs : EffectNeeds.None) with { OptionalGuides = [PlaneRole.Depth] };

    [Description("Water mirrors the scene of the whole picture, so a window reads its own pixels alone")]
    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => Drawn(new Picture.Frame(), context, (Some<Picture>(new Picture.Frame()), context.Guide(PlaneRole.Depth))).Bind(water => reads(water)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Mirrored(s_light).Bind(whole => Drawn(input, context, whole)).Map(water => Some<EffectResult>(context.Generated(water).Converted(s_light, context.Encoding)));

    private Fin<SeaView> Drawn(Picture input, EffectContext context, (Option<Picture> Light, Option<Picture> Depth) whole)
        => (context.View, Waves.Traverse(number => context.Supply.Seas.At(number - 1).ToFin(Fault.Of(ImagingReason.Missing, (nameof(Waves), number)))).As()).Apply((camera, relief) => new SeaView(this, input.Converted(context.Encoding, s_light), camera) {
            Depth = context.Guide(PlaneRole.Depth), SunlightShare = context.Above.Map(sky => context.Sunlight(sky, Level)), Relief = relief, Surroundings = context.Surroundings, Window = context.Window,
            Whole = whole.Light, WholeDepth = whole.Depth,
        }).As();

    private static WeatherWind Blown(double across, double along)
        => WeatherWind.Breeze with {
            VelocityX = UnitsNet.Speed.FromMetersPerSecond(across),
            VelocityZ = UnitsNet.Speed.FromMetersPerSecond(along),
            Roughness = UnitsNet.Length.FromMillimeters(0.2),
        };
}

[Description("A scene with water in it. Linear Rec.709")]
public sealed record SeaView(Sea Settings, Picture Scene, Camera Camera) : PictureGenerator {
    public Option<Picture> Depth { get; init; }
    [Description("Share of the strongest sun or moon reaching each pixel, with rainfall in alpha")] public Option<Picture> SunlightShare { get; init; }
    [Description("The waves, their foam and what else rides on them")] public Option<SeaRelief> Relief { get; init; }
    [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
    [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Light of that larger picture at any size. Without it the water mirrors this part alone")] public Option<Picture> Whole { get; init; }
    public Option<Picture> WholeDepth { get; init; }
}
