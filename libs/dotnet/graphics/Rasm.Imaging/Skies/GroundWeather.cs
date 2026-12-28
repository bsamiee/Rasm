using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a storm leaves on a scene in meters: wet and darker faces, puddles that mirror it, and snow that lies, drifts and thaws")]
public sealed record GroundWeather : IEffect<GroundWeather> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static GroundWeather Default { get; } = new();
    public static GroundWeather Downpour { get; } = new() { Storm = WeatherStorm.Downpour };
    public static GroundWeather Drying { get; } = new() { Start = NodaTime.Duration.FromHours(1) };
    public static GroundWeather Snowfall { get; } = new() { Storm = WeatherStorm.Snowfall, Ground = Ground.Field, Start = NodaTime.Duration.FromHours(3) };
    public static GroundWeather WinterNight { get; } = new() { Storm = WeatherStorm.WinterNight, Start = NodaTime.Duration.FromHours(8) };

    [Description("Spells of weather one after another. The storm that drives rain and a wet pane in the same picture")]
    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    [Description("How the ground soaks, holds puddles and carries snow")]
    public Ground Ground { get; init; } = Ground.Street;

    [Description("Moment of the storm at which the picture starts"), Range(0d, double.PositiveInfinity), Usual(0d, 86400d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromMinutes(20);

    [Description("Sun the scene stands in, by which its colors are told from its shade. None for an overcast sky")]
    public Option<EffectLamp.Distant> Sun { get; init; }

    [Description("Light a white face takes from the whole sky, in the values of the picture")]
    public Vector3 Sky { get; init; } = new(0.8f);

    [Description("Height of the ground where the depth of the scene is not known")]
    public UnitsNet.Length Level { get; init; }

    [Description("Steps a reflection takes through the scene"), Range(1, 128), Usual(16d, 48d)]
    public int Steps { get; init; } = 32;

    [Description("Keeps the ground under a roof or a tree of the scene dry")]
    public bool Sheltered { get; init; } = true;

    [Description("Places the weather reaches. None for all of them")]
    public Option<Coverage> Cover { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Cover.Map(static cover => cover.Needs).IfNone(EffectNeeds.None) + (Clock.Needs with { OptionalGuides = [PlaneRole.Depth] });

    public Seq<SceneSight> Sights(EffectContext context) => Sheltered ? [Storm.Sight(Start + Clock.At(context).Time)] : [];

    [Description("Wet ground mirrors the scene of the whole picture, so a window reads its own pixels and those the slope of a face is told by")]
    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from place in Cover.Traverse(held => held.Reach(context)).As()
           from ground in Settled(new Picture.Frame(), context, (Some<Picture>(new Picture.Frame()), context.Guide(PlaneRole.Depth))).ToOption()
           from reach in reads(ground).ToOption()
           select reach | place.IfNone(new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Mirrored(s_light).Bind(whole => Settled(input, context, whole)).Map(ground => Some<EffectResult>(context.Generated(ground).Converted(s_light, context.Encoding)));

    private Fin<GroundWeatherView> Settled(Picture input, EffectContext context, (Option<Picture> Light, Option<Picture> Depth) whole)
        => from camera in context.View
           from cover in Cover.Traverse(held => held.Plane(input, context)).As()
           select new GroundWeatherView(this, input.Converted(context.Encoding, s_light), camera, (Start + Clock.At(context).Time).TotalSeconds) {
               Depth = context.Guide(PlaneRole.Depth), SunlightShare = context.Above.Map(sky => context.Sunlight(sky, Level)), Cover = cover.Flatten(), Surroundings = context.Surroundings, Window = context.Window,
               Whole = whole.Light, WholeDepth = whole.Depth, Shelter = Sights(context).Choose(sight => context.Sights.Find(sight)).Head,
           };
}

[Description("A scene wetted, flooded or snowed under by a storm. Linear Rec.709")]
public sealed record GroundWeatherView(GroundWeather Settings, Picture Scene, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : PictureGenerator {
    public Option<Picture> Depth { get; init; }
    [Description("Share of the weather each place takes, in red")] public Option<Picture> Cover { get; init; }
    [Description("Share of the light of its sun that reaches each pixel, in red")] public Option<Picture> SunlightShare { get; init; }
    [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Light of that larger picture at any size. Without it wet ground mirrors this part alone")] public Option<Picture> Whole { get; init; }
    [Description("Meters to the first thing that stands in the way of the fall, with the camera that looks along it")] public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
    public Option<Picture> WholeDepth { get; init; }
    [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
}
