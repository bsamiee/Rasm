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
using Rhino.DocObjects;
using Rhino.Render;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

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

    // --- [SUN]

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

    public static Seq<Step<Sun>> Shining(LocalDateTime local, params Seq<Step<Sun>> site)
        => [.. site, At(local), Step.Set(static (Sun sun) => sun.Enabled, value: true)];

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

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class SunWindow {
    public LocalDateTime Start { get; }
    public LocalDateTime End { get; }
    public Period Step { get; }

    public AnimationProperties.CaptureTypes CaptureType
        => Step.HasTimeComponent ? AnimationProperties.CaptureTypes.DaySunStudy : AnimationProperties.CaptureTypes.SeasonalSunStudy;

    public Seq<LocalDateTime> Frames {
        get {
            long stride = Step.ToDuration().BclCompatibleTicks;
            return toSeq(Enumerable.Range(0, int.CreateChecked(Period.Between(Start, End, PeriodUnits.Ticks).Ticks / stride) + 1).Select(index => Start.PlusTicks(index * stride)));
        }
    }

    // --- [WINDOWS]

    public static Fin<SunWindow> Day(LocalDate date, LocalTime from, LocalTime until, Period step) => Validated(date.At(from), date.At(until), step);

    public static Fin<SunWindow> Season(LocalDate from, LocalDate until, LocalTime at, Period step) => Validated(from.At(at), until.At(at), step);

    [MethodShape]
    public static Fin<SunWindow> Validated(LocalDateTime start, LocalDateTime end, Period step) => TryCreate(start, end, step, out SunWindow? window, out Fault<RhinoReason>? fault) ? window : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref LocalDateTime start, ref LocalDateTime end, ref Period step)
        => validationError = Fault.Rejection(Rule(start, end, step), RhinoReason.Invalid);

    private static Fin<Unit> Rule(LocalDateTime start, LocalDateTime end, Period step)
        => (Fault.Unless(start <= end, RhinoReason.Invalid, (start, end)),
            Fault.Unless(start.Year >= Sun.MinYear && end.Year <= Sun.MaxYear, RhinoReason.OutOfRange, (start, end, Sun.MinYear, Sun.MaxYear)),
            Fault.Unless(step.Years is 0 && step.Months is 0 && (step.HasTimeComponent
                    ? !step.HasDateComponent && start.Date == end.Date : start.TimeOfDay == end.TimeOfDay), RhinoReason.Invalid, step)
                .Bind(_ => Try.lift(step.ToDuration).Run())
                .Bind(span => Conversions.Whole(span, step.HasTimeComponent ? NodaTime.Duration.FromMinutes(1) : NodaTime.Duration.FromDays(1)))
                .Bind(static count => Fault.Unless(count > 0, RhinoReason.OutOfRange, count)))
            .Apply(static (_, _, _) => unit)
            .As();

    // --- [ANIMATION]

    public static Fin<Option<SunWindow>> Read(AnimationProperties properties)
        => properties.CaptureType switch {
            AnimationProperties.CaptureTypes.DaySunStudy => Studied(properties, Period.FromMinutes(properties.MinutesBetweenFrames)),
            AnimationProperties.CaptureTypes.SeasonalSunStudy => Studied(properties, Period.FromDays(properties.DaysBetweenFrames)),
            _ => Option<SunWindow>.None,
        };

    private static Fin<Option<SunWindow>> Studied(AnimationProperties held, Period step)
        => Try.lift(() => (
            Start: new LocalDateTime(held.StartYear, held.StartMonth, held.StartDay, held.StartHour, held.StartMinutes, held.StartSeconds),
            End: new LocalDateTime(held.EndYear, held.EndMonth, held.EndDay, held.EndHour, held.EndMinutes, held.EndSeconds)))
            .Run().Bind(times => Validated(times.Start, times.End, step)).Map(Some);

    public Unit Write(AnimationProperties properties)
        => ignore((
            (properties.StartYear, properties.StartMonth, properties.StartDay, properties.StartHour, properties.StartMinutes, properties.StartSeconds) =
                (Start.Year, Start.Month, Start.Day, Start.Hour, Start.Minute, Start.Second),
            (properties.EndYear, properties.EndMonth, properties.EndDay, properties.EndHour, properties.EndMinutes, properties.EndSeconds) =
                (End.Year, End.Month, End.Day, End.Hour, End.Minute, End.Second),
            properties.CaptureType = CaptureType,
            Step.HasTimeComponent switch {
                true => properties.MinutesBetweenFrames = (int)Step.ToDuration().TotalMinutes,
                false => properties.DaysBetweenFrames = (int)Step.ToDuration().TotalDays,
            }));
}

public sealed record SunPaths(Map<LocalTime, Seq<Seq<Point3d>>> Analemmas, Seq<Point3d> Vertices, Seq<MeshFace> Faces) {
    public IO<Mesh> ToMesh()
        => Scopes.Transfer(static () => new Mesh(), mesh =>
            from vertices in IO.lift(() => mesh.Vertices.AddVertices(Vertices))
            from faces in IO.lift(() => mesh.Faces.AddFaces(Faces))
            from normals in IO.lift(() => mesh.Normals.ComputeNormals())
            select mesh);

    public static IO<SunPaths> Of(SunSite site, int year, Sphere dome, int lineMinutes = 60, int dayStep = 1)
        => from valid in IO.lift(() => (
                   Fault.Unless(dome.IsValid, RhinoReason.Invalid, dome),
                   Fault.Unless(year >= Sun.MinYear && year <= Sun.MaxYear, RhinoReason.OutOfRange, year),
                   Fault.Unless(lineMinutes > 0 && NodaConstants.MinutesPerDay % lineMinutes is 0, RhinoReason.OutOfRange, lineMinutes),
                   Fault.Unless(dayStep > 0, RhinoReason.OutOfRange, dayStep))
               .Apply(static (_, _, _, _) => unit)
               .As())
           let slots = NodaConstants.MinutesPerDay / lineMinutes
           let rows = (CalendarSystem.Iso.GetDaysInYear(year) - 1) / dayStep + 1
           let first = new LocalDate(year, 1, 1).AtMidnight().WithOffset(site.Standard).ToInstant()
           let at = fun((int index) => first + NodaTime.Duration.FromDays(index / slots * dayStep) + NodaTime.Duration.FromMinutes(index % slots * (long)lineMinutes))
           from start in IO.lift(SunSite.Universal(first))
           from last in IO.lift(SunSite.Universal(at(rows * slots - 1)))
           from sky in IO.lift(() => Enumerable.Range(0, rows * slots).Select(index => site.Direction(at(index))).ToImmutableArray())
           let north = Math.SinCos(site.North.Radians.ToDouble())
           let latitude = Math.SinCos(site.Place.Latitude.Radians.ToDouble())
           let axis = new Vector3d(latitude.Cos * north.Cos, latitude.Cos * north.Sin, latitude.Sin)
           let noons = Enumerable.Range(0, rows).Select(row => (Row: row, Declination: sky[row * slots + slots / 2] * axis)).ToImmutableArray()
           let covered = Band(sky, slots, noons.MaxBy(static noon => noon.Declination).Row, noons.MinBy(static noon => noon.Declination).Row)
           let corners = toSeq(covered.Flatten().Distinct()).Strict()
           let positions = corners.AsEnumerable().Index().ToDictionary(static row => row.Item, static row => row.Index)
           select new SunPaths(
               toMap(toSeq(Enumerable.Range(0, slots)).Map(slot => (
                   LocalTime.Midnight.PlusMinutes(slot * (long)lineMinutes),
                   Arcs(toSeq(Enumerable.Range(0, rows)).Map(row => sky[row * slots + slot]).Strict()).Map(arc => arc.Map(point => Projected(dome, point)).Strict()).Strict()))),
               corners.Map(corner => Projected(dome, corner switch {
                   { Low: var low, High: var high } when low == high => sky[low],
                   { Low: var low, High: var high } => Horizon(sky[low], sky[high]),
               })).Strict(),
               covered.Map(polygon => new MeshFace(positions[polygon[0]], positions[polygon[1]], positions[polygon[2]], positions[polygon[^1]])).Strict());

    private static Seq<Seq<Vector3d>> Arcs(Seq<Vector3d> loop)
        => toSeq(Enumerable.Range(0, loop.Count)).Find(index => loop[index].Z <= 0d).Match(
            Some: below => toSeq(Enumerable.Range(below, loop.Count))
                .Map(step => (First: loop[step % loop.Count], Second: loop[(step + 1) % loop.Count]))
                .Fold((Arcs: Seq<Seq<Vector3d>>(), Open: Seq<Vector3d>()), static (cut, edge) => (edge.First.Z > 0d, edge.Second.Z > 0d) switch {
                    (true, true) => (cut.Arcs, cut.Open.Add(edge.Second)),
                    (true, false) => (cut.Arcs.Add(cut.Open.Add(Horizon(edge.First, edge.Second))), Seq<Vector3d>()),
                    (false, true) => (cut.Arcs, Seq(Horizon(edge.First, edge.Second), edge.Second)),
                    (false, false) => cut,
                }).Arcs,
            None: () => Seq(loop.Add(loop[0])));

    private static Vector3d Horizon(Vector3d from, Vector3d to) => from + (to - from) * (from.Z / (from.Z - to.Z));

    private static Seq<Seq<(int Low, int High)>> Band(ImmutableArray<Vector3d> sky, int slots, int june, int december)
        => (from row in toSeq(Enumerable.Range(Math.Min(june, december), Math.Abs(december - june)))
            from slot in toSeq(Enumerable.Range(0, slots <= 2 ? slots - 1 : slots))
            let next = (slot + 1) % slots
            select Seq(row * slots + slot, row * slots + next, (row + 1) * slots + next, (row + 1) * slots + slot))
            .Bind(quad => quad.ForAll(corner => sky[corner].Z > 0d) switch {
                true => Seq(quad.Map(static corner => (corner, corner))),
                false => Seq(Seq(quad[0], quad[1], quad[2]), Seq(quad[0], quad[2], quad[3]))
                    .Filter(triangle => triangle.Exists(corner => sky[corner].Z > 0d))
                    .Map(triangle => Clipped(sky, triangle)),
            })
            .Strict();

    private static Seq<(int Low, int High)> Clipped(ImmutableArray<Vector3d> sky, Seq<int> corners)
        => corners.Zip(corners.Tail.Add(corners[0])).Bind(edge => (Math.Sign(sky[edge.First].Z), Math.Sign(sky[edge.Second].Z)) switch {
            (1, -1) => Seq((edge.First, edge.First), Crossing(edge.First, edge.Second)),
            (-1, 1) => Seq(Crossing(edge.First, edge.Second)),
            (0 or 1, _) => Seq((edge.First, edge.First)),
            _ => Seq<(int, int)>(),
        }).Strict();

    private static (int Low, int High) Crossing(int from, int to) => (Math.Min(from, to), Math.Max(from, to));

    private static Point3d Projected(Sphere dome, Vector3d sky) => dome.Center + dome.Radius * sky;
}
