using System.Numerics;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using SuperLinq;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

internal enum BedPressure {
    Central,
    Eccentric,
    Edge,
    Departure,
}

internal sealed class Standing {
    private Standing(ThrustLine line, MasonryRing ring, RingSection section, Option<ThrustBand> leastWithin, Complex gravity,
        double safetyFactor, Option<(ThrustLine Least, Option<ThrustLine> Greatest)> range) {
        (Line, Weight, LeastWithin) = (line, Complex.Abs(ring.Resultant) / Complex.Abs(gravity), leastWithin);
        IncludesFill = ring.Blocks.Exists(static loads => loads.Count > 1);
        Mortared = section.Ring is { Joint: > 0d, Count: > 1 };
        SafetyFactor = safetyFactor;
        _load = Complex.Abs(ring.Resultant);
        PushRange = range.Map(held => (held.Least.Thrust / _load, held.Greatest.Map(high => high.Thrust / _load)));
        Beds = line.Joints.Map((joint, ordinal) => new Bed(ordinal, joint, At(joint), line.Joints.Count - 1)).Strict();
        Limiting = leastWithin.IsSome ? Beds.Max(static bed => bed.Pressure) : BedPressure.Departure;
        _band = new(() => MiddleThird(section));
        _traces = new(() => leastWithin.IsSome ? Traced(line, Beds) : Seq((BedPressure.Departure, line.Polygon.Vertices)));
        _stationing = new(() =>
            from path in StationedPolyline.Validated(line.Polygon.Vertices).ToOption()
            from crown in path.Closest(new Complex(0d, section.Profile.Rise))
            select (path, crown.Station));
    }

    private readonly Lazy<Option<(StationedPolyline Path, double Crown)>> _stationing;
    private readonly Lazy<(Seq<Complex> Inside, Seq<Complex> Outside)> _band;
    private readonly Lazy<Seq<(BedPressure Pressure, Seq<Complex> Points)>> _traces;
    private readonly double _load;

    public ThrustLine Line { get; }

    public double Weight { get; }

    public bool IncludesFill { get; }

    public bool Mortared { get; }

    public double SafetyFactor { get; }

    public Option<(double Least, Option<double> Greatest)> PushRange { get; }

    public Option<ThrustBand> LeastWithin { get; }

    public double Push => Line.Thrust / _load;

    public bool Stands => Limiting != BedPressure.Departure;

    public BedPressure Limiting { get; }

    public readonly record struct Bed(int Ordinal, JointThrust Result, BedPressure Pressure, int Last) {
        public bool IsBearing => Ordinal == 0 || Ordinal == Last;
        public JointThrust Governing => Result.Faces.Fold(Result,
            static (held, face) => (face.Normal <= 0d ? double.PositiveInfinity : double.Abs(face.Eccentricity))
                > (held.Normal <= 0d ? double.PositiveInfinity : double.Abs(held.Eccentricity)) ? face : held);
        public string Name(System.Globalization.CultureInfo culture) => Ordinal == 0 ? "Left bearing"
            : Ordinal == Last ? "Right bearing" : string.Create(culture, $"Joint {Ordinal}");
    }

    public Option<Bed> AtBed(int ordinal) => Beds.At(ordinal);

    public Seq<Bed> Beds { get; }

    public (Seq<Complex> Inside, Seq<Complex> Outside) Band => _band.Value;

    public Seq<(BedPressure Pressure, Seq<Complex> Points)> Traces => _traces.Value;

    private BedPressure At(JointThrust joint) => Line.Contains(joint, ThrustBand.MiddleThird) ? BedPressure.Central
        : Line.Contains(joint, s_innerBed) ? BedPressure.Eccentric
        : Line.Contains(joint, ThrustBand.Ring) ? BedPressure.Edge
        : BedPressure.Departure;

    private static Seq<(BedPressure Pressure, Seq<Complex> Points)> Traced(ThrustLine line, Seq<Bed> beds)
        => toSeq(beds.Zip(beds.Tail, static (first, last) =>
                first.Pressure.CompareTo(last.Pressure) >= 0 ? first.Pressure : last.Pressure)
            .Zip(line.Paths, static (pressure, points) => (Pressure: pressure, Points: points))
            .GroupAdjacent(static span => span.Pressure))
            .Map(run => (run.Key, (run.First().Points + toSeq(run.Skip(1)).Bind(static span => span.Points.Tail)).Strict())).Strict();

    public Seq<Seq<Complex>> Sweep(double phase, double length)
        => _stationing.Value.ToSeq().Bind(section => Seq(0d, section.Path.Length)
            .Map(end => section.Path.Between(double.Lerp(section.Crown, end, double.Max(0d, phase - length)),
                double.Lerp(section.Crown, end, phase)))
            .Filter(static path => path.Count > 1)).Strict();

    private static readonly ThrustBand s_innerBed = ThrustBand.Create(0.9d);
    private static readonly Seq<ThrustBand> s_bands = [ThrustBand.MiddleThird, s_innerBed, ThrustBand.Ring];

    private sealed record Section(ArchShape Shape, ArchRing Ring, Option<WallFill> Fill, Complex Gravity, bool UnsupportedWall);

    private static readonly ICache<Section, Fin<Standing>> s_solved =
        new ConcurrentLruBuilder<Section, Fin<Standing>>().WithCapacity(64).Build();

    public static Atom<long> Updated { get; } = Atom(0L);

    private static Complex Gravity(Arch arch) => new(-arch.Span.Frame.XAxis.Z, -arch.Up.Z);

    public static bool HasOutOfPlaneGravity(Arch arch) => double.Abs(arch.Span.Frame.ZAxis.Z) > ArchProfile.Tolerance;

    public static Option<Standing> Of(Arch arch) => Solve(arch).ToOption();

    public static Fin<Standing> Solve(Arch arch)
        => arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)).Bind(section => Solved(Input(arch, section.Ring), section, default));

    public static Option<Fin<Standing>> Known(Arch arch) => arch.Section.Match(
        Some: section => s_solved.TryGet(Input(arch, section.Ring), out Fin<Standing> held) ? Some(held) : None,
        None: static () => Some(Fin.Fail<Standing>(Fault.Of(ArchReason.Line, subject: null))));

    public static Widget Prepare(Arch arch)
        => arch.Section.Map(section => {
            Section key = Input(arch, section.Ring);
            return s_solved.TryGet(key, out _) ? Widget.Empty : Prepare(key, token => ignore(Solved(key, section, token)));
        }).IfNone(Widget.Empty);

    private static Widget Prepare(object key, Func<CancellationToken, Unit> work)
        => Widget.Deferred(key, IO.liftAsync(env => Task.Run(() => work(env.Token), env.Token)).Map(static _ => Widget.Empty));

    private static Section Input(Arch arch, ArchRing ring) {
        Complex gravity = Gravity(arch);
        double projection = Complex.Abs(gravity);
        Option<WallFill> fill = arch.Wall.Filter(_ => projection > ArchProfile.Tolerance).Map(wall => new WallFill(
            wall.CrestElevation.Match(
                Some: crest => (crest - arch.Facing.Origin.Z) / (arch.Length * projection),
                None: () => (wall.Top - arch.Stilt) / arch.Length * -gravity.Imaginary / projection),
            wall.Depth / arch.Ring.Map(static body => body.Depth).IfNone(wall.Depth)));
        return new(arch.Shape, ring, fill, gravity, UnsupportedWall(arch));
    }

    private static bool UnsupportedWall(Arch arch) => arch.Wall.IsSome
        && (HasOutOfPlaneGravity(arch) || Gravity(arch).Imaginary >= -ArchProfile.Tolerance);

    private static Fin<Standing> Solved(Section key, RingSection section, CancellationToken token)
        => s_solved.TryGet(key, out Fin<Standing> held) ? held : Keep(key, Analyze(key, section, token), token);

    private static Fin<Standing> Keep(Section key, Fin<Standing> result, CancellationToken token)
        => token.IsCancellationRequested || result.Match(Succ: static _ => false, Fail: static error => error.Is(Errors.Cancelled))
            ? Errors.Cancelled : Published(s_solved.GetOrAdd(key, _ => result));

    private static Fin<Standing> Published(Fin<Standing> result) => ignore(Updated.Swap(static revision => revision + 1L)).Return(result);

    private static Fin<Standing> Analyze(Section key, RingSection section, CancellationToken token)
        => from allowed in Fault.Unless(!key.UnsupportedWall, ArchReason.WallGravityOutsideSection, (object?)null)
           from ring in section.Masonry(key.Fill, key.Gravity, token)
           from assessment in ring.Assess(s_bands, token)
           select assessment switch {
               ThrustAssessment.Compression held => new Standing(held.Line, ring, section, held.Band, key.Gravity, held.SafetyFactor, Some((held.Least, held.Greatest))),
               ThrustAssessment.Departure held => new Standing(held.Trial, ring, section, None, key.Gravity, held.SafetyFactor, None),
           };

    public static string Sentence(Arch arch)
        => Solve(arch).Match(
            Succ: standing => $"{(HasOutOfPlaneGravity(arch) ? "Projected gravity · " : "")}{Sentence(arch, standing)}",
            Fail: error => Unavailable(arch, error));

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? ArchReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? ArchReason.WallGravityOutsideSection.Message
            : error.IsType<GeometryError.Unstable<int>>() ? "No compression-only line at the beds"
            : "Joint forces unavailable";

    public static string Sentence(Arch arch, Option<Standing> standing)
        => standing.Map(static held => held.Limiting).IfNone(BedPressure.Departure) switch {
            BedPressure.Central => "Stands, line in the middle third",
            BedPressure.Eccentric => "Stands, line outside the middle third",
            BedPressure.Edge => "Barely stands, line at its edge",
            BedPressure.Departure when arch.Wall.IsSome => "No compression line in the loaded ring",
            BedPressure.Departure => "Cannot stand alone",
        };

    private static (Seq<Complex> Inside, Seq<Complex> Outside) MiddleThird(RingSection section) {
        Seq<Joint> profile = section.Middle.Filter(stone => section.Raised(stone) > 0d).Map(stone => {
            (double from, double to) = section.Stones[stone];
            double height = section.Raised(stone);
            return section.Stations.Zip(section.Sections, (at, joint) => at > from && at < to
                ? joint with { Extrados = section.Outer(at, height) }
                : joint).Strict();
        }).IfNone(section.Sections);
        double limit = (double)ThrustBand.MiddleThird;
        return (profile.Map(joint => joint.At(-limit)).Strict(), profile.Map(joint => joint.At(limit)).Strict());
    }

    // --- [THINNEST]

    private sealed record Thickness(Section Section);

    private static readonly ICache<Thickness, Seq<Landmark>> s_thinnest =
        new ConcurrentLruBuilder<Thickness, Seq<Landmark>>().WithCapacity(64).Build();

    public static Seq<Landmark> Places(ArchState state) => Sized(state, key => Computed(key, default));

    public static Seq<Landmark> KnownPlaces(ArchState state) => Sized(state, key => s_thinnest.TryGet(key, out Seq<Landmark> marks) ? marks : []);

    public static Widget PreparePlaces(ArchState state) => Family(state).Map(key => s_thinnest.TryGet(key, out _)
        ? Widget.Empty : Prepare(key, token => ignore(Computed(key, token)))).IfNone(Widget.Empty);

    private static Seq<Landmark> Sized(ArchState state, Func<Thickness, Seq<Landmark>> read)
        => Family(state).Map(key => read(key).Map(mark => mark with { At = mark.At * state.Span }).Strict()).IfNone([]);

    private static Option<Thickness> Family(ArchState state) {
        Section current = Bare(state.Arch, state.Stone);
        Section placed = Bare(state.Placed, state.Placed.Ring.IfNone(state.Stone));
        return current == placed && !current.UnsupportedWall && Complex.Abs(current.Gravity) > ArchProfile.Tolerance
            ? Some(new Thickness(current)) : None;
    }

    private static Section Bare(Arch arch, ArchRing ring)
        => Input(arch, ring.Facing() with { Crown = 1d, Joint = ring.Joint / arch.Length });

    private static Seq<Landmark> Computed(Thickness key, CancellationToken token)
        => s_thinnest.TryGet(key, out Seq<Landmark> held) ? held : Remember(key, Thinnest(key.Section, token), token);

    private static Seq<Landmark> Remember(Thickness key, Seq<Landmark> landmarks, CancellationToken token)
        => token.IsCancellationRequested ? [] : s_thinnest.GetOrAdd(key, _ => landmarks);

    private static Seq<Landmark> Thinnest(Section key, CancellationToken token) {
        (ArchShape shape, ArchRing ring, Option<WallFill> fill, Complex gravity, _) = key;
        double least = shape.Type.Focus.IsSome ? double.Max(0.004d, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : 0.004d;
        double most = double.Min(0.6d, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Func<double, Fin<MasonryRing>> section = memoUnsafe((double size) => new RingSection(shape, ring with { Crown = size }).Masonry(fill, gravity, token));
        Option<double> standing = ParameterSpan.Validated(least, most).ToOption()
            .Bind(span => MasonryRing.Critical(section, span, ThrustBand.Ring, 1e-5, token).ToOption());
        Option<double> third =
            from low in standing.Filter(static crown => crown < 0.45d)
            from narrow in ParameterSpan.Validated(low, double.Min(most, 0.45d)).ToOption()
            from crown in MasonryRing.Critical(section, narrow, ThrustBand.MiddleThird, 1e-5, token).ToOption()
            where crown < 0.45d
            select crown;
        return (standing.Filter(static crown => crown < 0.5d).Map(static crown => new Landmark(crown, "Thinnest that stands")).ToSeq()
            + third.Map(static crown => new Landmark(crown, "Middle third")).ToSeq()).Strict();
    }
}
