using System.Drawing;
using MathNet.Numerics.RootFinding;
using NodaTime;
using Rasm.RhinoCommon.Document;
using Rhino.DocObjects;
using Rhino.Render;
using UnitsNet;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SunSite {

    // --- [SITES]

    private static readonly Offset s_minStandard = Offset.FromHours(-12);
    private static readonly Offset s_maxStandard = Offset.FromHours(13);
    private static readonly NodaTime.Duration s_maxSaving = NodaTime.Duration.FromMinutes(120);

    private SunSite(GeoCoordinate place, Angle north, Offset standard, Option<NodaTime.Duration> saving) => (Place, North, Standard, Saving) = (place, north, standard, saving);

    public GeoCoordinate Place { get; }
    public Angle North { get; }
    public Offset Standard { get; }
    public Option<NodaTime.Duration> Saving { get; }

    public Offset Wall => Standard + Offset.FromSeconds(Minutes * NodaConstants.SecondsPerMinute);

    private double Hours => Standard.Seconds / (double)NodaConstants.SecondsPerHour;

    private int Minutes => Saving.Map(static saving => (int)saving.TotalMinutes).IfNone(0);

    public static Fin<SunSite> Validated(GeoCoordinate place, Angle north, Offset standard, Option<NodaTime.Duration> saving)
        => Clock(standard, saving).Map(clock => new SunSite(place, north, clock.Standard, clock.Saving));

    public static Fin<SunSite> Read(Sun sun)
        => (GeoCoordinate.From(sun.Latitude, sun.Longitude),
         Clock(
             Offset.FromSeconds((int)Math.Round(sun.TimeZone * NodaConstants.SecondsPerHour, MidpointRounding.ToEven)),
             Conversions.Present(sun.DaylightSavingOn, NodaTime.Duration.FromMinutes(sun.DaylightSavingMinutes))))
            .Apply((place, clock) => new SunSite(place, Angle.FromDegrees(Quantities.Exact(sun.North)), clock.Standard, clock.Saving))
            .As();

    public static Fin<SunSite> Placed(GeoCoordinate place, Angle north, ZonedDateTime moment)
        => moment.GetZoneInterval() switch {
            var interval => Validated(place, north, interval.StandardOffset,
                Conversions.Present(interval.Savings > Offset.Zero, NodaTime.Duration.FromSeconds(interval.Savings.Seconds))),
        };

    public static IO<SunSite> Here(Angle north, LocalDateTime moment)
        => from located in Products.Accepted(static () => (Sun.Here(out double latitude, out double longitude), (Latitude: latitude, Longitude: longitude)))
           from zone in IO.lift(DateTimeZoneProviders.Tzdb.GetSystemDefault)
           from site in IO.lift(GeoCoordinate.From(located.Latitude, located.Longitude).Bind(place => Placed(place, north, moment.InZoneLeniently(zone))))
           select site;

    private static Fin<(Offset Standard, Option<NodaTime.Duration> Saving)> Clock(Offset standard, Option<NodaTime.Duration> saving)
        => (Fault.Unless(standard >= s_minStandard && standard <= s_maxStandard, RhinoReason.OutOfRange, standard),
         Fault.Unless(saving.ForAll(static held => held >= NodaTime.Duration.Zero && held <= s_maxSaving), RhinoReason.OutOfRange, saving))
            .Apply((_, _) => (Standard: standard, Saving: saving))
            .As();

    // --- [DOCUMENTS]

    public static LocalDateTime Moment(Sun sun) => LocalDateTime.FromDateTime(sun.GetDateTime(DateTimeKind.Local)).With(TimeAdjusters.TruncateToSecond);

    public IO<Unit> Write(Sun sun)
        => IO.lift(() => {
            (sun.Latitude, sun.Longitude, sun.North) = (Place.Latitude.Degrees.ToDouble(), Place.Longitude.Degrees.ToDouble(), North.Degrees.ToDouble());
            (sun.TimeZone, sun.DaylightSavingOn) = (Hours, Saving.IsSome);
            Saving.Iter(_ => sun.DaylightSavingMinutes = Minutes);
        });

    public IO<Unit> SetDateTime(Sun sun, LocalDateTime local)
        => IO.lift(() => Universal(InstantOf(local))).Bind(utc => IO.lift(() => sun.SetDateTime(utc, DateTimeKind.Utc)));

    public IO<LocalDateTime> Now(TimeProvider clock)
        => IO.lift(() => clock.GetCurrentInstant().WithOffset(Wall).LocalDateTime.With(TimeAdjusters.TruncateToSecond));

    public Instant InstantOf(LocalDateTime local) => local.WithOffset(Wall).ToInstant();

    // --- [SAMPLING]

    public IO<SunSample> Sample(LocalDateTime local)
        => Observed(sun => Universal(InstantOf(local)).Map(utc => {
            sun.SetDateTime(utc, DateTimeKind.Utc);
            double altitude = sun.Altitude;
            return new SunSample(
                sun.Vector, Angle.FromDegrees(Quantities.Exact(sun.Azimuth)), Angle.FromDegrees(Quantities.Exact(altitude)), Sun.ColorFromAltitude(altitude),
                Sun.JulianDay(Hours, Minutes, local.ToDateTimeUnspecified(), local.TimeOfDay.TickOfDay / (double)NodaConstants.TicksPerHour));
        }));

    internal IO<T> Observed<T>(Func<Sun, Fin<T>> read)
        => (from sun in use(static () => new Sun { Accuracy = Sun.Accuracies.Maximum })
            from placed in Write(sun)
            from value in IO.lift(read(sun))
            select value).Bracket();

    internal static Fin<DateTime> Universal(Instant at)
        => Fault.Unless(s_dated.Contains(at.InUtc().Date), RhinoReason.OutOfRange, at).Map(_ => DateTime.SpecifyKind(at.ToDateTimeUtc(), DateTimeKind.Unspecified));

    // --- [DAYS]

    private const double RiseAltitude = -0.833d;
    private const double HourAccuracy = 1e-6d;
    private const double SlopeStep = 1e-3d;
    private const int RootIterations = 100;

    private static readonly DateInterval s_dated = new(new LocalDate(1971, 1, 1), new LocalDate(2105, 12, 31));

    public Fin<SunDay> Day(LocalDate date)
        => from dated in Fault.Unless(s_dated.Contains(date), RhinoReason.OutOfRange, date)
           let site = (Latitude: Place.Latitude.Degrees.ToDouble(), Longitude: Place.Longitude.Degrees.ToDouble(), Hours, Minutes, Day: date.ToDateTimeUnspecified())
           let altitude = fun((double hour) => Sun.AltitudeFromValues(site.Latitude, site.Longitude, site.Hours, site.Minutes, site.Day, hour))
           let peak = Enumerable.Range(0, NodaConstants.HoursPerDay + 1).Select(static hour => (double)hour).MaxBy(altitude)
           from noon in Root(hour => (altitude(hour + SlopeStep) - altitude(hour - SlopeStep)) / (2d * SlopeStep), Math.Max(peak - 1d, 0d), Math.Min(peak + 1d, NodaConstants.HoursPerDay))
           from daylight in Lit(altitude, noon, RiseAltitude)
           from twilight in Lit(altitude, noon, Sun.TwilightZone())
           select new SunDay(At(date, noon), new NodaTime.Interval(At(date, daylight.Rise), At(date, daylight.Set)), new NodaTime.Interval(At(date, twilight.Rise), At(date, twilight.Set)));

    private Instant At(LocalDate date, double hour)
        => date.AtMidnight().WithOffset(Wall).ToInstant() + NodaTime.Duration.FromHours(hour);

    private static Fin<(double Rise, double Set)> Lit(Func<double, double> altitude, double noon, double threshold)
        => altitude(noon) <= threshold
            ? (noon, noon)
            : (Edge(altitude, threshold, 0d, noon), Edge(altitude, threshold, NodaConstants.HoursPerDay, noon)).Apply(static (rise, set) => (rise, set)).As();

    private static Fin<double> Edge(Func<double, double> altitude, double threshold, double outer, double noon)
        => altitude(outer) >= threshold ? outer : Root(hour => altitude(hour) - threshold, Math.Min(outer, noon), Math.Max(outer, noon));

    private static Fin<double> Root(Func<double, double> function, double start, double end)
        => Brent.TryFindRoot(function, start, end, HourAccuracy, RootIterations, out double root)
            ? root
            : Fault.Of(RhinoReason.Missing, (start, end));
}

public sealed record SunSample(Vector3d Direction, Angle Azimuth, Angle Altitude, Color Color, double JulianDay);

public sealed record SunDay(Instant Noon, NodaTime.Interval Daylight, NodaTime.Interval Twilight);

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class SunWindow {

    // --- [STATE]

    public LocalDateTime Start { get; }

    public LocalDateTime End { get; }

    public Period Step { get; }

    public AnimationProperties.CaptureTypes CaptureType => Step.HasTimeComponent ? AnimationProperties.CaptureTypes.DaySunStudy : AnimationProperties.CaptureTypes.SeasonalSunStudy;

    public Seq<LocalDateTime> Frames {
        get {
            long step = Step.ToDuration().BclCompatibleTicks;
            return toSeq(Enumerable.Range(0, int.CreateChecked(Period.Between(Start, End, PeriodUnits.Ticks).Ticks / step) + 1).Select(index => Start.PlusTicks(index * step)));
        }
    }

    // --- [WINDOWS]

    public static Fin<SunWindow> Day(LocalDate date, LocalTime from, LocalTime until, Period step)
        => Validated(date.At(from), date.At(until), step);

    public static Fin<SunWindow> Season(LocalDate from, LocalDate until, LocalTime at, Period step)
        => Validated(from.At(at), until.At(at), step);

    public static Fin<SunWindow> Validated(LocalDateTime start, LocalDateTime end, Period step)
        => TryCreate(start, end, step, out SunWindow? window, out Fault<RhinoReason>? fault) ? window : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref LocalDateTime start, ref LocalDateTime end, ref Period step)
        => validationError = Fault.Rejection(Rule(start, end, step), RhinoReason.Invalid);

    private static Fin<Unit> Rule(LocalDateTime start, LocalDateTime end, Period step)
        => (Fault.Unless(start <= end, RhinoReason.Invalid, (start, end)),
         Fault.Unless(step.Years is 0 && step.Months is 0 && (step.HasTimeComponent ? !step.HasDateComponent && start.Date == end.Date : start.TimeOfDay == end.TimeOfDay), RhinoReason.Invalid, step)
             .Bind(_ => Conversions.Whole(step.ToDuration(), step.HasTimeComponent ? NodaTime.Duration.FromMinutes(1) : NodaTime.Duration.FromDays(1)))
             .Bind(static count => Fault.Unless(count > 0, RhinoReason.OutOfRange, count)))
            .Apply(static (_, _) => unit)
            .As();

    // --- [ANIMATION]

    public static Fin<Option<SunWindow>> Read(AnimationProperties properties)
        => properties.CaptureType switch {
            AnimationProperties.CaptureTypes.DaySunStudy => Studied(properties, Period.FromMinutes(properties.MinutesBetweenFrames)),
            AnimationProperties.CaptureTypes.SeasonalSunStudy => Studied(properties, Period.FromDays(properties.DaysBetweenFrames)),
            _ => Option<SunWindow>.None,
        };

    private static Fin<Option<SunWindow>> Studied(AnimationProperties held, Period step)
        => Validated(
            new LocalDateTime(held.StartYear, held.StartMonth, held.StartDay, held.StartHour, held.StartMinutes, held.StartSeconds),
            new LocalDateTime(held.EndYear, held.EndMonth, held.EndDay, held.EndHour, held.EndMinutes, held.EndSeconds),
            step).Map(Some);

    public void Write(AnimationProperties properties) {
        (properties.StartYear, properties.StartMonth, properties.StartDay, properties.StartHour, properties.StartMinutes, properties.StartSeconds) =
            (Start.Year, Start.Month, Start.Day, Start.Hour, Start.Minute, Start.Second);
        (properties.EndYear, properties.EndMonth, properties.EndDay, properties.EndHour, properties.EndMinutes, properties.EndSeconds) =
            (End.Year, End.Month, End.Day, End.Hour, End.Minute, End.Second);
        properties.CaptureType = CaptureType;
        (properties.MinutesBetweenFrames, properties.DaysBetweenFrames) = Step.HasTimeComponent
            ? ((int)Step.ToDuration().TotalMinutes, properties.DaysBetweenFrames)
            : (properties.MinutesBetweenFrames, (int)Step.ToDuration().TotalDays);
    }
}
