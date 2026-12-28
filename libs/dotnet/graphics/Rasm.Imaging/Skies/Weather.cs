using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;
using Rasm.Storage.Digests;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record WeatherWind {
    [Description("The wind a native record states")]
    public static WeatherWind Of(shading_weather_wind stated)
        => new() {
            VelocityX = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.X), VelocityY = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.Y), VelocityZ = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.Z),
            Roughness = UnitsNet.Length.FromMeters(stated.roughness), Gustiness = stated.gustiness, GustLength = UnitsNet.Length.FromMeters(stated.gust_length),
            GustLife = NodaTime.Duration.FromSeconds(stated.gust_life), Seed = stated.seed,
        };

    [Description("The wind as a native record states it")]
    public shading_weather_wind Parameters()
        => new() {
            velocity = new Vector3((float)VelocityX.MetersPerSecond, (float)VelocityY.MetersPerSecond, (float)VelocityZ.MetersPerSecond), roughness = (float)Roughness.Meters,
            gustiness = Gustiness, gust_length = (float)GustLength.Meters, gust_life = (float)GustLife.TotalSeconds, seed = Seed,
        };

    [Description("Mean velocity at a height above the ground in meters a second along the axes of the world, as smoke, sparks and a flag take it there")]
    public Vector3 Velocity(UnitsNet.Length height) {
        Vector3 blown = ShadingTypes.shading_weather_wind_at(Parameters(), (float)height.Meters);
        return new Vector3(blown.X, -blown.Z, blown.Y);
    }
}

public sealed partial record WeatherSpell {
    [Description("The spell a native record states")]
    public static WeatherSpell Of(shading_weather_spell stated)
        => new() {
            Wind = WeatherWind.Of(stated.wind),
            Fall = new WeatherPrecipitation {
                Rate = UnitsNet.Speed.FromMillimetersPerHour(stated.fall.rate), Frozen = stated.fall.frozen, Temperature = UnitsNet.Temperature.FromKelvins(stated.fall.temperature),
                Mist = UnitsNet.ReciprocalLength.FromInverseMeters(stated.fall.mist), Seed = stated.fall.seed,
            },
            Seconds = NodaTime.Duration.FromSeconds(stated.seconds), Onset = NodaTime.Duration.FromSeconds(stated.onset), Drying = UnitsNet.Speed.FromMillimetersPerHour(stated.drying),
            Air = UnitsNet.Temperature.FromKelvins(stated.air), Sunshine = UnitsNet.Irradiance.FromWattsPerSquareMeter(stated.sunshine),
        };
}

public sealed partial record WeatherPrecipitation {
    [Description("What falls as a native record states it")]
    public shading_weather_precipitation Parameters()
        => new() { rate = (float)Rate.MillimetersPerHour, frozen = Frozen, temperature = (float)Temperature.Kelvins, mist = (float)Mist.InverseMeters, seed = Seed };
}

public sealed partial record WeatherStorm {
    [Description("Direction in the world its rain and snow come from at a time since it began, by the wind of the spell that blows then. It is that of their water on average, two meters above the ground")]
    public Vector3 FallsFrom(NodaTime.Duration time)
        => Spells.Fold((Begun: NodaTime.Duration.Zero, Spell: Option<WeatherSpell>.None), (held, spell) => held.Begun <= NodaTime.Duration.Max(time, NodaTime.Duration.Zero) ? (held.Begun + spell.Seconds, Some(spell)) : held)
            .Spell.Map(static spell => ShadingTypes.shading_weather_slant(spell.Wind.Parameters(), spell.Fall.Parameters(), height: 2f).slant)
            .Map(static slant => Vector3.Normalize(new Vector3(-slant.X, slant.Y, 1f))).IfNone(Vector3.UnitZ);

    internal SceneSight Sight(NodaTime.Duration time) => new(new Vector4(FallsFrom(time), 0f));
}

[Description("Rain, sleet or snow of a storm between the camera and a scene in meters. Its wind runs along x, y and z, y up and z against the second axis of the world")]
public sealed record Weather : IEffect<Weather> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static Weather Default { get; } = new();
    public static Weather Downpour { get; } = new() { Storm = WeatherStorm.Downpour, Look = Precipitation.DrivenRain };
    public static Weather Snowfall { get; } = new() { Storm = WeatherStorm.Snowfall, Look = Precipitation.Snow };
    public static Weather Blizzard { get; } = new() { Storm = WeatherStorm.Blizzard, Look = Precipitation.DrivenSnow };
    public static Weather WinterNight { get; } = new() { Storm = WeatherStorm.WinterNight, Look = Precipitation.Snow };

    [Description("Spells of weather one after another, each with its wind and what falls. The last goes on for good. One storm drives rain, a wet pane and wet ground alike")]
    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    [Description("How drops and flakes are drawn, beside what the storm says of their count, width and speed")]
    public Precipitation Look { get; init; } = Precipitation.Rain;

    [Description("Moment of the storm at which the picture starts"), Range(0d, double.PositiveInfinity), Usual(0d, 3600d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromSeconds(300);

    [Description("Lamps and suns that light the drops, beside what the picture shows"), MaxLength(64)]
    public Seq<EffectLamp> Lamps { get; init; }

    [Description("Way in meters the camera travels each second in the world. Snow streams toward a moving car")]
    public Vector3 Travel { get; init; }

    [Description("Keeps the air under a roof or a tree of the scene clear of what falls")]
    public bool Sheltered { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs with { OptionalGuides = [PlaneRole.Depth] };

    public Seq<SceneSight> Sights(EffectContext context) => Sheltered ? [Storm.Sight(Start + Clock.At(context).Time)] : [];

    [Description("A drop shows the scene of the whole picture, so a window reads its own pixels alone")]
    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => Falling(new Picture.Frame(), context, Some((Input: (Picture)new Picture.Frame(), Context: context))).Bind(falling => reads(falling)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surveyed().Bind(whole => Falling(input, context, whole)).Map(falling => Some<EffectResult>(context.Generated(falling).Converted(s_light, context.Encoding)));

    private Fin<WeatherView> Falling(Picture input, EffectContext context, Option<(Picture Input, EffectContext Context)> whole)
        => context.View.Map(camera => new WeatherView(this, camera, (Start + Clock.At(context).Time).TotalSeconds) {
            Scene = Some(input.Converted(context.Encoding, s_light)), Depth = context.Guide(PlaneRole.Depth), Window = context.Window, Surroundings = context.Surroundings,
            Whole = whole.Map(static held => held.Input.Converted(held.Context.Encoding, s_light)), Shelter = Sights(context).Choose(sight => context.Sights.Find(sight)).Head,
        });
}

[Description("What a storm lets fall between a camera and the scene. Linear Rec.709")]
public sealed record WeatherView(Weather Settings, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : PictureGenerator {
    [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    [Description("Larger picture this one is a part of, with the place of its first pixel there. Rain then falls alike on both sides of a border")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Light of that larger picture at any size. Without it drops show this part alone")] public Option<Picture> Whole { get; init; }
    [Description("Meters to the first thing that stands in the way of the fall, with the camera that looks along it")] public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
}

[Description("The picture seen through a pane that rain strikes, breath fogs and a hand wipes. Drops grow, run down and join from frame to frame")]
public sealed record WetPane : IEffect<WetPane> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static WetPane Default { get; } = new();
    public static WetPane Downpour { get; } = new() { Storm = WeatherStorm.Downpour, Pane = Drops.Downpour };
    public static WetPane AfterRain { get; } = new() { Storm = new WeatherStorm { Spells = [WeatherSpell.Clearing] }, Pane = Drops.AfterRain };
    public static WetPane Fogged { get; } = new() { Storm = new WeatherStorm { Spells = [WeatherSpell.Clearing] }, Pane = Drops.Fogged };
    public static WetPane Waxed { get; } = new() { Pane = Drops.Waxed };

    [Description("Weather that strikes the pane")]
    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    [Description("Size and face of the pane, how its glass holds water, and the drops on it at the start")]
    public Drops Pane { get; init; } = Drops.Rain;

    [Description("Strokes of a hand, a wiper or a breath, in meters from the upper left corner of the pane"), MaxLength(64)]
    public Seq<DropsStroke> Strokes { get; init; }

    [Description("Moment of the storm at which the picture starts"), Range(0d, double.PositiveInfinity), Usual(0d, 3600d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromSeconds(300);

    [Description("Longest time the drops move at once. A frame that lasts longer moves them several times, and 0 lets them stand"), Range(0d, 0.1d), Usual(0.008d, 0.05d)]
    public NodaTime.Duration Step { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Runs => Step > NodaTime.Duration.Zero && Clock.Pace is not 0f;

    public EffectNeeds Needs => Clock.Needs with { Shot = Runs };

    [Description("A drop shows the scene of the whole picture, so a window reads its own pixels and those beside them")]
    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => reads(new PaneFrame(this, new Picture.Frame()) { Whole = Some<Picture>(new Picture.Frame()) }).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from whole in context.Surveyed()
           from pane in context.Shot.Filter(shot => Runs && context.Time.IsSome && !shot.Unstated && context.Number >= 0).Match<Fin<PaneFrame>>(
               Some: shot => Streamed(shot.Rate, context),
               None: () => new PaneFrame(this, input) { Time = Clock.At(context).Time, Runs = Runs && context.Time.IsSome })
           select Some<EffectResult>(context.Generated(pane with {
               Picture = input.Converted(context.Encoding, s_light),
               Passing = None,
               Window = context.Window,
               Whole = whole.Map(static held => held.Input.Converted(held.Context.Encoding, s_light)),
           }).Converted(s_light, context.Encoding));

    [Description("The pane at the frame drawn. The steps that lead to it are stated by their numbers and the settings of their moments, so none waits for the picture of an earlier frame")]
    private Fin<PaneFrame> Streamed(double rate, EffectContext context) {
        int steps = int.Max(int.CreateSaturating(double.Ceiling(double.Abs(Clock.Pace) / rate / Step.TotalSeconds)), 1);
        double pace = steps * rate;
        UInt128 key = new XxHash128().Integer(context.Alone.Key()).Integer(BitConverter.DoubleToUInt64Bits(pace)).GetCurrentHashAsUInt128();
        return (Picture.Table([Vector4.Zero]), PixelExtent.Validated(1, 1)).Apply(static (nothing, least) => (Nothing: nothing, Least: least)).As().Bind(passing => {
            return Built(context.Number * steps);

            Fin<PaneFrame> Built(int number) {
                NodaTime.Duration moment = NodaTime.Duration.FromSeconds(number / pace);
                return context.Alone.At(moment).Map(static held => (WetPane)held).Map(pane => new PaneFrame(pane, passing.Nothing) {
                    Number = number,
                    Key = new XxHash128().Integer(key).Integer(number).GetCurrentHashAsUInt128(),
                    Earlier = earlier => Built(earlier).Map(StreamFrame (before) => before),
                    Time = pane.Clock.At(context with { Time = Some(moment) }).Time,
                    Interval = Some(NodaTime.Duration.FromSeconds(double.Abs(pane.Clock.Pace) / pace)),
                    Passing = Some(passing.Least),
                });
            }
        });
    }
}

[Description("A picture seen through a wet pane, in linear Rec.709. Its drops go on from the picture before. One drawn on the way to another moves them and shows nothing")]
public sealed record PaneFrame(WetPane Settings, Picture Picture) : StreamFrame(Picture) {
    [Description("Larger picture this one is a part of, with the place of its first pixel there. The pane covers all of it")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Scene behind the whole pane at any size, for a part of a larger picture. Without it drops show that part alone")] public Option<Picture> Whole { get; init; }
    [Description("Water on the pane, drawn as it is in place of the drops of a storm: height in millimeters, slope to the right and down, and micrometers of fog")] public Option<Picture> Form { get; init; }
}
