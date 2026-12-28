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

public sealed record GroundWeather : IEffect<GroundWeather> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static GroundWeather Default { get; } = new();
    public static GroundWeather Downpour { get; } = new() { Storm = WeatherStorm.Downpour };
    public static GroundWeather Drying { get; } = new() { Start = NodaTime.Duration.FromHours(1) };
    public static GroundWeather Snowfall { get; } = new() { Storm = WeatherStorm.Snowfall, Ground = Ground.Field, Start = NodaTime.Duration.FromHours(3) };
    public static GroundWeather WinterNight { get; } = new() { Storm = WeatherStorm.WinterNight, Start = NodaTime.Duration.FromHours(8) };

    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    public Ground Ground { get; init; } = Ground.Street;

    [Range(0d, double.PositiveInfinity)]
    [Usual(0d, 86400d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromMinutes(20);

    public Option<EffectLamp.Distant> Sun { get; init; }

    public Vector3 Sky { get; init; } = new(0.8f);

    public UnitsNet.Length Level { get; init; }

    [Range(1, 128)]
    [Usual(16d, 48d)]
    public int Steps { get; init; } = 32;

    public bool Sheltered { get; init; } = true;

    public Option<Coverage> Cover { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Cover.Map(static cover => cover.Needs).IfNone(EffectNeeds.None) + (Clock.Needs with { OptionalGuides = [PlaneRole.Depth] });

    public Seq<SceneSight> Sights(EffectContext context) => Sheltered ? [Storm.Sight(Start + Clock.At(context).Time)] : [];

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
               Whole = whole.Light, WholeDepth = whole.Depth, Shelter = Sights(context).Choose(context.Sights.Find).Head,
           };
}

public sealed record GroundWeatherView(GroundWeather Settings, Picture Scene, Camera Camera, double Time) : PictureGenerator {
    public Option<Picture> Depth { get; init; }
    public Option<Picture> Cover { get; init; }
    public Option<Picture> SunlightShare { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Whole { get; init; }
    public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
    public Option<Picture> WholeDepth { get; init; }
    public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
}
