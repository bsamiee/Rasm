using System.Drawing;
using MathNet.Numerics.RootFinding;
using NodaTime;
using NodaTime.Text;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Render;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class ClockFormat {
    public static readonly ClockFormat HourMinute12 = new(0, "h:mm tt");
    public static readonly ClockFormat HourMinuteSecond12 = new(1, "h:mm:ss tt");
    public static readonly ClockFormat HourMinute24 = new(2, "HH:mm");
    public static readonly ClockFormat HourMinuteSecond24 = new(3, "HH:mm:ss");

    public string Pattern { get; }

    public ClockFormat Next() => Get((Key + 1) % Items.Count);
}

[SmartEnum]
public sealed partial class ClockZone {
    public static readonly ClockZone Local = new("Local: {0}",
        Preference.Of(IO.lift(static () => ClockFormat.Get(SupportOptions.LabelFormatLoc())), static format => IO.lift(() => SupportOptions.SetLabelFormatLoc(format.Key))),
        static at => at.TimeOfDay);

    public static readonly ClockZone Utc = new("UTC: {0}",
        Preference.Of(IO.lift(static () => ClockFormat.Get(SupportOptions.LabelFormatUtc())), static format => IO.lift(() => SupportOptions.SetLabelFormatUtc(format.Key))),
        static at => at.ToInstant().InUtc().TimeOfDay);

    public string Template { get; }
    public Preference<ClockFormat> Format { get; }

    [UseDelegateFromConstructor]
    public partial LocalTime TimeOf(OffsetDateTime at);

    public IO<string> Text(OffsetDateTime at) => Format.Read.Map(format => LocalText.Of(Template, LocalTimePattern.Create(format.Pattern, LocalText.Culture).Format(TimeOf(at))).Local);
}

public sealed record SunSite {
    private readonly Transform _rotation;

    private SunSite(GeoCoordinate place, Angle north, Offset standard, Option<NodaTime.Duration> saving) {
        (Place, North, Standard, Saving) = (place, north, standard, saving);
        _rotation = Transform.Rotation(north.Radians.ToDouble() - Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
    }

    public GeoCoordinate Place { get; }
    public Angle North { get; }
    public Offset Standard { get; }
    public Option<NodaTime.Duration> Saving { get; }

    public Offset Wall => Standard + Offset.FromSeconds(Minutes * NodaConstants.SecondsPerMinute);

    private double Hours => Standard.Seconds / (double)NodaConstants.SecondsPerHour;

    private int Minutes => Saving.Map(static saving => (int)saving.TotalMinutes).IfNone(0);

    private static DateInterval Supported => new(new LocalDate(Sun.MinYear, 1, 1), new LocalDate(Sun.MaxYear, 12, 31));

    [MethodShape]
    public static Fin<SunSite> Validated(GeoCoordinate place, Angle north, Offset standard, Option<NodaTime.Duration> saving)
        => (Fault.Unless(standard >= Offset.FromHours(-12) && standard <= Offset.FromHours(13), RhinoReason.OutOfRange, standard),
            saving.Traverse(static span => Conversions.Whole(span, NodaTime.Duration.FromMinutes(1))
                .Bind(minutes => Fault.Unless(minutes <= 120, RhinoReason.OutOfRange, span))).As())
            .Apply((_, _) => new SunSite(place, north, standard, saving)).As();

    public static Fin<SunSite> Read(Sun sun)
        => from place in GeoCoordinate.From(sun.Latitude, sun.Longitude)
           from standard in Try.lift(() => Offset.FromSeconds(int.CreateChecked(double.Round(sun.TimeZone * NodaConstants.SecondsPerHour, MidpointRounding.ToEven)))).Run()
           from site in Validated(place, Angle.FromDegrees(Quantities.Exact(sun.North)), standard, Conversions.Present(sun.DaylightSavingOn, NodaTime.Duration.FromMinutes(sun.DaylightSavingMinutes)))
           select site;

    public static IO<SunSite> Of(RhinoDoc doc) => RenderSettingsSource.Read(doc, static settings => use(() => settings.Sun).Bind(static sun => IO.lift(Read(sun))).Bracket());

    public static Fin<SunSite> Placed(GeoCoordinate place, Angle north, ZonedDateTime moment) {
        NodaTime.TimeZones.ZoneInterval interval = moment.GetZoneInterval();
        return interval.Savings > Offset.Zero
            ? Validated(place, north, interval.StandardOffset, Some(NodaTime.Duration.FromSeconds(interval.Savings.Seconds)))
            : Validated(place, north, moment.Offset, None);
    }

    public static IO<SunSite> Here(Angle north, LocalDateTime moment)
        => from located in Calls.Accepted(static () => (Sun.Here(out double latitude, out double longitude), (Latitude: latitude, Longitude: longitude)))
           from zone in IO.lift(DateTimeZoneProviders.Tzdb.GetSystemDefault)
           from site in IO.lift(GeoCoordinate.From(located.Latitude, located.Longitude).Bind(place => Placed(place, north, moment.InZoneLeniently(zone))))
           select site;

    // --- [DOCUMENTS]

    public static LocalDateTime Moment(Sun sun) => LocalDateTime.FromDateTime(sun.GetDateTime(DateTimeKind.Local)).With(TimeAdjusters.TruncateToSecond);

    public Step<Sun> Written
        => Step.Then<Sun>(sun => Located(Place, North).Run(sun)
            .Bind(located => IO.lift(() => ignore((located.TimeZone, located.DaylightSavingOn, located.DaylightSavingMinutes) = (
                Hours, Saving.IsSome, Saving.Map(_ => Minutes).IfNone(located.DaylightSavingMinutes)))))
            .Bind(zoned => IO.lift(() => Fault.Unless(sun.IsValid, RhinoReason.Invalid, this).Map(_ => sun))));

    public static Step<Sun> Located(GeoCoordinate place, Angle north)
        => Step.Write<Sun>(sun => IO.lift(() => ignore((sun.Latitude, sun.Longitude, sun.North) =
            (place.Latitude.Degrees.ToDouble(), place.Longitude.Degrees.ToDouble(), north.Degrees.ToDouble()))));

    public Step<Sun> Dated(LocalDateTime local)
        => Step.Write<Sun>(sun => IO.lift(() => Universal(InstantOf(local))).Bind(_ => IO.lift(() => {
            sun.ManualControlOn = false;
            sun.SetDateTime(DateTime.SpecifyKind(local.ToDateTimeUnspecified(), DateTimeKind.Local), DateTimeKind.Local);
        })));

    public static Step<Sun> At(LocalDateTime local) => Step.Then<Sun>(sun => IO.lift(() => Read(sun)).Bind(site => site.Dated(local).Run(sun)));

    public static Step<RenderSettings> Lighting(LocalDateTime local, params Seq<Step<Sun>> site)
        => RenderSettingsSource.Part(static settings => settings.Sun,
            [.. site, At(local), Step.Set<Sun, bool>(static sun => sun.Enabled, static (sun, on) => sun.Enabled = on, value: true)]);

    public static IO<LocalDateTime> MomentOf(RhinoDoc doc)
        => RenderSettingsSource.Read(doc, static settings => use(() => settings.Sun).Bind(static sun => IO.lift(() => Moment(sun))).Bracket());

    public IO<LocalDateTime> Now(TimeProvider clock) => IO.lift(() => clock.GetCurrentInstant().WithOffset(Wall).LocalDateTime.With(TimeAdjusters.TruncateToSecond));

    public Instant InstantOf(LocalDateTime local) => local.WithOffset(Wall).ToInstant();

    public Vector3d Direction(Instant at)
        => _rotation * -Sun.SunDirection(Place.Latitude.Degrees.ToDouble(), Place.Longitude.Degrees.ToDouble(), at.ToDateTimeUtc());

    // --- [SAMPLING]

    public IO<SunSample> Sample(LocalDateTime local)
        => (from sun in use(static () => new Sun { Accuracy = Sun.Accuracies.Maximum })
            from placed in Written.Run(sun)
            from timed in Dated(local).Run(sun)
            let altitude = sun.Altitude
            from sample in IO.lift(() => new SunSample(
                -sun.Vector, Angle.FromDegrees(Quantities.Exact(sun.Azimuth)), Angle.FromDegrees(Quantities.Exact(altitude)), Sun.ColorFromAltitude(altitude),
                Sun.JulianDay(Hours, Minutes, local.ToDateTimeUnspecified(), local.TimeOfDay.TickOfDay / (double)NodaConstants.TicksPerHour)))
            select sample).Bracket();

    internal static Fin<DateTime> Universal(Instant at) => Fault.Unless(Supported.Contains(at.InUtc().Date), RhinoReason.OutOfRange, at).Map(_ => at.ToDateTimeUtc());

    // --- [DAYS]

    private const double SlopeStep = 1e-3d;

    public Fin<SunDay> Day(LocalDate date, Option<Angle> twilight = default)
        => from dated in Fault.Unless(Supported.Contains(date), RhinoReason.OutOfRange, date)
           let site = (Latitude: Place.Latitude.Degrees.ToDouble(), Longitude: Place.Longitude.Degrees.ToDouble(), Hours, Minutes, Day: date.ToDateTimeUnspecified())
           let altitude = fun((double hour) => Sun.AltitudeFromValues(site.Latitude, site.Longitude, site.Hours, site.Minutes, site.Day, hour, fast: false))
           let riseAltitude = -0.833d
           let civilTwilight = -6d
           let peak = Enumerable.Range(0, NodaConstants.HoursPerDay + 1).Select(static hour => (double)hour).MaxBy(altitude)
           from noon in Root(hour => (altitude(hour + SlopeStep) - altitude(hour - SlopeStep)) / (2d * SlopeStep),
               Math.Max(peak - 1d, 0d), Math.Min(peak + 1d, NodaConstants.HoursPerDay))
           from daylight in Lit(altitude, noon, riseAltitude)
           from dusk in Lit(altitude, noon, twilight.Map(static angle => angle.Degrees.ToDouble()).IfNone(civilTwilight))
           select new SunDay(At(date, noon), new NodaTime.Interval(At(date, daylight.Rise), At(date, daylight.Set)),
               new NodaTime.Interval(At(date, dusk.Rise), At(date, dusk.Set)));

    private Instant At(LocalDate date, double hour) => date.AtMidnight().WithOffset(Wall).ToInstant() + NodaTime.Duration.FromHours(hour);

    private static Fin<(double Rise, double Set)> Lit(Func<double, double> altitude, double noon, double threshold)
        => altitude(noon) <= threshold ? (noon, noon)
            : (Edge(altitude, threshold, 0d, noon), Edge(altitude, threshold, NodaConstants.HoursPerDay, noon)).Apply(static (rise, set) => (rise, set)).As();

    private static Fin<double> Edge(Func<double, double> altitude, double threshold, double outer, double noon)
        => altitude(outer) >= threshold ? outer : Root(hour => altitude(hour) - threshold, Math.Min(outer, noon), Math.Max(outer, noon));

    private static Fin<double> Root(Func<double, double> function, double start, double end)
        => Brent.TryFindRoot(function, start, end, accuracy: 1e-6d, maxIterations: 100, out double root)
            ? root
            : Fault.Of(RhinoReason.Missing, (start, end));
}

public sealed record SunSample(Vector3d Direction, Angle Azimuth, Angle Altitude, Color Color, double JulianDay);

public sealed record SunDay(Instant Noon, NodaTime.Interval Daylight, NodaTime.Interval Twilight);
