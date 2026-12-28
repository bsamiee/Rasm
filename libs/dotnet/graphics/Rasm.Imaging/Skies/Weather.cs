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
    public static WeatherWind Of(shading_weather_wind stated)
        => new() {
            VelocityX = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.X), VelocityY = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.Y), VelocityZ = UnitsNet.Speed.FromMetersPerSecond(stated.velocity.Z),
            Roughness = UnitsNet.Length.FromMeters(stated.roughness), Gustiness = stated.gustiness, GustLength = UnitsNet.Length.FromMeters(stated.gust_length),
            GustLife = NodaTime.Duration.FromSeconds(stated.gust_life), Seed = stated.seed,
        };

    public shading_weather_wind Parameters()
        => new() {
            velocity = new Vector3((float)VelocityX.MetersPerSecond, (float)VelocityY.MetersPerSecond, (float)VelocityZ.MetersPerSecond), roughness = (float)Roughness.Meters,
            gustiness = Gustiness, gust_length = (float)GustLength.Meters, gust_life = (float)GustLife.TotalSeconds, seed = Seed,
        };

    public Vector3 Velocity(UnitsNet.Length height) {
        Vector3 blown = ShadingTypes.shading_weather_wind_at(Parameters(), (float)height.Meters);
        return new Vector3(blown.X, -blown.Z, blown.Y);
    }
}

public sealed partial record WeatherSpell {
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
    public shading_weather_precipitation Parameters()
        => new() { rate = (float)Rate.MillimetersPerHour, frozen = Frozen, temperature = (float)Temperature.Kelvins, mist = (float)Mist.InverseMeters, seed = Seed };
}

public sealed partial record WeatherStorm {
    public Vector3 FallsFrom(NodaTime.Duration time)
        => Spells.Fold((Begun: NodaTime.Duration.Zero, Spell: Option<WeatherSpell>.None), (held, spell) => held.Begun <= NodaTime.Duration.Max(time, NodaTime.Duration.Zero) ? (held.Begun + spell.Seconds, Some(spell)) : held)
            .Spell.Map(static spell => ShadingTypes.shading_weather_slant(spell.Wind.Parameters(), spell.Fall.Parameters(), height: 2f).slant)
            .Map(static slant => Vector3.Normalize(new Vector3(-slant.X, slant.Y, 1f))).IfNone(Vector3.UnitZ);

    internal SceneSight Sight(NodaTime.Duration time) => new(new Vector4(FallsFrom(time), 0f));
}

public sealed record Weather : IEffect<Weather> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static Weather Default { get; } = new();
    public static Weather Downpour { get; } = new() { Storm = WeatherStorm.Downpour, Look = Precipitation.DrivenRain };
    public static Weather Snowfall { get; } = new() { Storm = WeatherStorm.Snowfall, Look = Precipitation.Snow };
    public static Weather Blizzard { get; } = new() { Storm = WeatherStorm.Blizzard, Look = Precipitation.DrivenSnow };
    public static Weather WinterNight { get; } = new() { Storm = WeatherStorm.WinterNight, Look = Precipitation.Snow };

    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    public Precipitation Look { get; init; } = Precipitation.Rain;

    public Option<KernelVolume> Crystal { get; init; }

    [Range(0d, double.PositiveInfinity)]
    [Usual(0d, 3600d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromSeconds(300);

    [MaxLength(64)]
    public Seq<EffectLamp> Lamps { get; init; }

    public Vector3 Travel { get; init; }

    public bool Sheltered { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs with { OptionalGuides = [PlaneRole.Depth] };

    public Seq<SceneSight> Sights(EffectContext context) => Sheltered ? [Storm.Sight(Start + Clock.At(context).Time)] : [];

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

public sealed record WeatherView(Weather Settings, Camera Camera, double Time) : PictureGenerator {
    public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Whole { get; init; }
    public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
}

public sealed record WetPane : IEffect<WetPane> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public static WetPane Default { get; } = new();
    public static WetPane Downpour { get; } = new() { Storm = WeatherStorm.Downpour, Pane = Drops.Downpour };
    public static WetPane AfterRain { get; } = new() { Storm = new WeatherStorm { Spells = [WeatherSpell.Clearing] }, Pane = Drops.AfterRain };
    public static WetPane Fogged { get; } = new() { Storm = new WeatherStorm { Spells = [WeatherSpell.Clearing] }, Pane = Drops.Fogged };
    public static WetPane Waxed { get; } = new() { Pane = Drops.Waxed };

    public WeatherStorm Storm { get; init; } = WeatherStorm.Shower;

    public Drops Pane { get; init; } = Drops.Rain;

    [MaxLength(64)]
    public Seq<DropsStroke> Strokes { get; init; }

    [Range(0d, double.PositiveInfinity)]
    [Usual(0d, 3600d)]
    public NodaTime.Duration Start { get; init; } = NodaTime.Duration.FromSeconds(300);

    [Range(0d, 0.1d)]
    [Usual(0.008d, 0.05d)]
    public NodaTime.Duration Step { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Runs => Step > NodaTime.Duration.Zero && Clock.Pace is not 0f;

    public EffectNeeds Needs => Clock.Needs with { Shot = Runs };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reach(new PaneFrame(this, new Picture.Frame()) { Whole = Some<Picture>(new Picture.Frame()) });

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from whole in context.Surveyed()
           from pane in context.Playback.Filter(_ => Runs).Match(
               Some: shot => Streamed(shot.Rate, context),
               None: () => new PaneFrame(this, input) { Time = Clock.At(context).Time, Runs = Runs && context.Time.IsSome })
           select Some<EffectResult>(context.Generated(pane with {
               Picture = input.Converted(context.Encoding, s_light),
               Passing = None,
               Window = context.Window,
               Whole = whole.Map(static held => held.Input.Converted(held.Context.Encoding, s_light)),
           }).Converted(s_light, context.Encoding));

    private Fin<PaneFrame> Streamed(double rate, EffectContext context) {
        int steps = int.Max(int.CreateSaturating(double.Ceiling(double.Abs(Clock.Pace) / rate / Step.TotalSeconds)), 1);
        double pace = steps * rate;
        UInt128 key = new XxHash128().Integer(context.Alone.Key()).Integer(BitConverter.DoubleToUInt64Bits(pace)).GetCurrentHashAsUInt128();
        return Picture.Table([Vector4.Zero]).Bind(nothing => {
            return Built(context.Number * steps);

            Fin<PaneFrame> Built(int number) {
                NodaTime.Duration moment = NodaTime.Duration.FromSeconds(number / pace);
                return context.Alone.At(moment).Map(static held => (WetPane)held).Map(pane => new PaneFrame(pane, nothing) {
                    Number = number,
                    Key = new XxHash128().Integer(key).Integer(number).GetCurrentHashAsUInt128(),
                    Earlier = earlier => Built(earlier).Map(StreamFrame (before) => before),
                    Time = pane.Clock.At(context with { Time = Some(moment) }).Time,
                    Interval = Some(NodaTime.Duration.FromSeconds(double.Abs(pane.Clock.Pace) / pace)),
                    Passing = Some(PixelExtent.Single),
                });
            }
        });
    }
}

public sealed record PaneFrame(WetPane Settings, Picture Picture) : StreamFrame(Picture) {
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Whole { get; init; }
    public Option<Picture> Form { get; init; }
}
