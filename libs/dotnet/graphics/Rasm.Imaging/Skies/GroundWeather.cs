using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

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

    [Description("Places the weather reaches. None for all of them")]
    public Option<Coverage> Cover { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Cover.Map(static cover => cover.Needs).IfNone(EffectNeeds.None) + (Clock.Needs with { OptionalGuides = [PlaneRole.Depth] });

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from camera in context.View
           from cover in Cover.Traverse(held => held.Plane(input, context)).As()
           select Some<EffectResult>(context.Field(new ProceduralField.GroundWeather(this, input.Converted(context.Encoding, s_light), camera, (Start + Clock.At(context).Time).TotalSeconds) {
               Depth = context.Guide(PlaneRole.Depth), Cover = cover.Flatten(), Surroundings = context.Surroundings,
           }).Converted(s_light, context.Encoding));
}
