using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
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
    private Standing(ThrustLine line, MasonryRing ring, RingSection section, Option<ThrustBand> leastWithin, Complex gravity, Option<WallFill> fill,
        double safetyFactor, Option<(ThrustLine Least, Option<ThrustLine> Greatest)> range) {
        (Line, Weight, LeastWithin) = (line, Complex.Abs(ring.Resultant) / Complex.Abs(gravity), leastWithin);
        Fill = fill.Filter(_ => ring.Blocks.Exists(static loads => loads.Count > 1));
        Mortared = section.Ring is { Joint: > 0d, Count: > 1 };
        SafetyFactor = safetyFactor;
        PushRange = range.Map(held => (held.Least.Thrust / Weight, held.Greatest.Map(high => high.Thrust / Weight)));
        Beds = line.Joints.Map((joint, ordinal) => new Bed(ordinal, joint, Governing(joint), Pressure(joint), line.Joints.Count - 1)).Strict();
        Limiting = leastWithin.IsSome ? Beds.Max(static bed => bed.Pressure) : BedPressure.Departure;
        _band = new(() => MiddleThird(section));
        _traces = new(() => leastWithin.IsSome ? Traced(line, Beds) : Seq((BedPressure.Departure, line.Polygon.Vertices)));
        _stationing = new(() =>
            from path in StationedPolyline.Validated(line.Polygon.Vertices).ToOption()
            from crown in path.Closest(new Complex(0d, section.Shape.Profile.Rise))
            select (path, crown.Station));

        BedPressure Pressure(JointThrust joint) => line.Contains(joint, ThrustBand.MiddleThird) ? BedPressure.Central
            : line.Contains(joint, s_innerBed) ? BedPressure.Eccentric
            : line.Contains(joint, ThrustBand.Ring) ? BedPressure.Edge
            : BedPressure.Departure;
    }

    private readonly Lazy<Option<(StationedPolyline Path, double Crown)>> _stationing;
    private readonly Lazy<(Seq<Complex> Inside, Seq<Complex> Outside)> _band;
    private readonly Lazy<Seq<(BedPressure Pressure, Seq<Complex> Points)>> _traces;

    public ThrustLine Line { get; }

    public double Weight { get; }

    public Option<WallFill> Fill { get; }

    public bool Mortared { get; }

    public double SafetyFactor { get; }

    public Option<(double Least, Option<double> Greatest)> PushRange { get; }

    public Option<ThrustBand> LeastWithin { get; }

    public double Push => Line.Thrust / Weight;

    public bool Stands => Limiting is not BedPressure.Departure;

    public BedPressure Limiting { get; }

    public readonly record struct Bed(int Ordinal, JointThrust Result, JointThrust Governing, BedPressure Pressure, int Last) {
        public bool IsBearing => Ordinal is 0 || Ordinal == Last;
        public string Name(System.Globalization.CultureInfo culture) => Ordinal is 0 ? "Left bearing"
            : Ordinal == Last ? "Right bearing" : string.Create(culture, $"Joint {Ordinal}");
    }

    private static JointThrust Governing(JointThrust joint)
        => joint.Cons(joint.Faces).MaxBy(static face => (face.Normal <= 0d,
            face.Normal <= 0d ? -face.Normal : double.Abs(face.Eccentricity))) ?? joint;

    public Option<Bed> AtBed(int ordinal) => Beds.At(ordinal);

    public Seq<Bed> Beds { get; }

    public (Seq<Complex> Inside, Seq<Complex> Outside) Band => _band.Value;

    public Seq<(BedPressure Pressure, Seq<Complex> Points)> Traces => _traces.Value;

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

    public static Atom<long> Updated { get; } = Atom(0L);

    private static readonly ConditionalWeakTable<Arch, InputKey> s_inputs = [];
    private static readonly Computations<Section, Fin<Standing>> s_solved = new(new SemaphoreSlim(int.Max(1, Environment.ProcessorCount - 1)),
        static (section, token) => Try.lift(() => Analyze(section, token)).Run(),
        static () => ignore(Updated.Swap(static revision => revision + 1L)));

    private static Complex Gravity(Arch arch) => new(-arch.Span.Frame.XAxis.Z, -arch.Up.Z);

    public static bool HasOutOfPlaneGravity(Arch arch) => double.Abs(arch.Span.Frame.ZAxis.Z) > ArchProfile.Tolerance;

    public static Option<Standing> Of(Arch arch) => Solve(arch).ToOption();

    private sealed record InputKey(Option<Section> Section);

    private static Option<Section> Key(Arch arch)
        => s_inputs.GetValue(arch, static value => new InputKey(value.Section.Map(section => Input(value, section.Ring)))).Section;

    private static Fin<Standing> Missing => Fault.Of(ArchReason.Line, subject: null);

    public static Fin<Standing> Solve(Arch arch)
        => Key(arch).Map(s_solved.Get).IfNone(Missing);

    public static Option<Fin<Standing>> Known(Arch arch) => Key(arch).Match(
        Some: s_solved.Known, None: static () => Some(Missing));

    public static Widget Prepare(Arch arch) => Request(arch, static _ => Widget.Empty);

    public static Widget Request(Arch arch, Func<Fin<Standing>, Widget> draw, Func<Widget>? waiting = null)
        => Key(arch).Match(Some: section => s_solved.Draw(section, draw, waiting), None: () => draw(Missing));

    public static bool SameSection(Arch first, Arch second) => Key(first) == Key(second);

    private static Section Input(Arch arch, ArchRing ring) {
        Complex gravity = Gravity(arch);
        double projection = Complex.Abs(gravity);
        Option<WallFill> fill = arch.Wall.Filter(_ => projection > ArchProfile.Tolerance).Map<WallFill>(wall => {
            double depth = arch.Ring.Map(static body => body.Depth).IfNone(wall.Depth);
            double span = arch.Length;
            double basis = arch.Facing.Origin.Z;
            double Height(double elevation) => (elevation - basis) / (span * projection);
            return wall.Stations.IsEmpty
                ? new WallFill.Uniform(wall.CrestElevation.Map(Height).IfNone(() => (wall.Top - arch.Stilt) * -gravity.Imaginary / (span * projection)),
                    wall.Depth / depth)
                : new WallFill.Profile(wall.Stations.Map(station => (station.Across / span, Height(station.CrestElevation), station.Depth / depth)).Strict());
        });
        return new(arch.Shape, ring, fill, gravity, UnsupportedWall(arch));
    }

    private static bool UnsupportedWall(Arch arch) => arch.Wall.IsSome
        && (HasOutOfPlaneGravity(arch) || Gravity(arch).Imaginary >= -ArchProfile.Tolerance);

    private static Fin<Standing> Analyze(Section key, CancellationToken token)
        => from allowed in Fault.Unless(!key.UnsupportedWall, ArchReason.WallGravityOutsideSection, (object?)null)
           let section = new RingSection(key.Shape, key.Ring)
           from ring in section.Masonry(key.Fill, key.Gravity, token)
           from assessment in ring.Assess(s_bands, token)
           select assessment switch {
               ThrustAssessment.Compression held => new Standing(held.Line, ring, section, held.Band, key.Gravity, key.Fill, held.SafetyFactor, Some((held.Least, held.Greatest))),
               ThrustAssessment.Departure held => new Standing(held.Trial, ring, section, None, key.Gravity, key.Fill, held.SafetyFactor, None),
           };

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? ArchReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? ArchReason.WallGravityOutsideSection.Message
            : error.IsType<GeometryError.Unstable<int>>() ? "No compression-only line at the beds"
            : "Joint forces unavailable";

    public static string Sentence(Arch arch, Option<Standing> standing)
        => standing.Map(static held => held.Limiting).IfNone(BedPressure.Departure) switch {
            BedPressure.Central or BedPressure.Eccentric or BedPressure.Edge when HasOutOfPlaneGravity(arch) => "Compression in projection · Out-of-plane stability unchecked",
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

    private static readonly Computations<Section, Seq<Landmark>> s_thinnest = new(new SemaphoreSlim(1),
        static (section, token) => Try.lift(() => Thinnest(section, token)).Run().IfFail(Seq<Landmark>()), static () => { });

    public static Seq<Landmark> Places(ArchState state)
        => Family(state).Map(s_thinnest.Get).Map(marks => Sized(state, marks)).IfNone([]);

    public static Seq<Landmark> KnownPlaces(ArchState state)
        => Family(state).Bind(s_thinnest.Known).Map(marks => Sized(state, marks)).IfNone([]);

    public static Widget PreparePlaces(ArchState state)
        => Family(state).Map(static section => s_thinnest.Draw(section, static _ => Widget.Empty)).IfNone(Widget.Empty);

    private static Seq<Landmark> Sized(ArchState state, Seq<Landmark> marks) => marks.Map(mark => mark with { At = mark.At * state.Span }).Strict();

    private static Option<Section> Family(ArchState state) {
        Section current = Bare(state.Arch, state.Stone);
        Section placed = Bare(state.Placed, state.Placed.Ring.IfNone(state.Stone));
        return current == placed && !current.UnsupportedWall && !HasOutOfPlaneGravity(state.Arch) && Complex.Abs(current.Gravity) > ArchProfile.Tolerance
            ? Some(current) : None;
    }

    private static Section Bare(Arch arch, ArchRing ring)
        => Input(arch, ring.Facing() with { Crown = 1d, Joint = ring.Joint / arch.Length });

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

    private sealed class Computations<TKey, T>(SemaphoreSlim workers, Func<TKey, CancellationToken, T> calculate, Action updated)
        where TKey : notnull where T : notnull {
        private readonly Lock _gate = new();
        private readonly Dictionary<TKey, Flight> _running = [];
        private readonly ICache<TKey, T> _recent = new ConcurrentLruBuilder<TKey, T>().WithCapacity(64).Build();

        private sealed class Flight(Func<Flight, Task<T>> run) : IDisposable {
            private readonly CancellationTokenSource _lifetime = new();
            private int _readers;

            internal CancellationToken Token => _lifetime.Token;
            internal Task<T> Result => field ??= Task.Run(() => run(this));
            internal void Join() => _readers++;
            internal bool Leave() => --_readers is 0;
            internal void Cancel() => _lifetime.Cancel();
            public void Dispose() => _lifetime.Dispose();
        }

        internal Option<T> Known(TKey key) => _recent.TryGet(key, out T? result) ? Some(result) : None;

        internal T Get(TKey key) => _recent.GetOrAdd(key, requested => calculate(requested, CancellationToken.None));

        internal Widget Draw(TKey key, Func<T, Widget> draw, Func<Widget>? waiting = null)
            => Widget.Deferred(key, IO.liftAsync(env => ReadAsync(key, env.Token)), draw, Known(key), waiting);

        private async Task<T> ReadAsync(TKey key, CancellationToken caller) {
            caller.ThrowIfCancellationRequested();
            (Task<T> work, Flight? flight) = Acquire(key);
            try {
                return await work.WaitAsync(caller).ConfigureAwait(false);
            } finally {
                Release(key, flight);
            }
        }

        private (Task<T> Work, Flight? Flight) Acquire(TKey key) {
            lock (_gate) {
                return Known(key).Match(
                    Some: static result => (Task.FromResult(result), (Flight?)null),
                    None: () => {
                        Flight running = _running.TryGetValue(key, out Flight? held) ? held : _running[key] = new Flight(flight => ComputeAsync(key, flight));
                        running.Join();
                        return (running.Result, running);
                    });
            }
        }

        private void Release(TKey key, Flight? flight) {
            lock (_gate) {
                if (flight is not null && flight.Leave() && _running.TryGetValue(key, out Flight? current) && current == flight) {
                    _running.Remove(key);
                    flight.Cancel();
                }
            }
        }

        private async Task<T> ComputeAsync(TKey key, Flight flight) {
            using Flight owned = flight;
            CancellationToken token = owned.Token;
            try {
                await workers.WaitAsync(token).ConfigureAwait(false);
                try {
                    T result = Store(key, calculate(key, token), token);
                    updated();
                    return result;
                } finally {
                    workers.Release();
                }
            } finally {
                lock (_gate) {
                    if (_running.TryGetValue(key, out Flight? current) && current == owned)
                        _running.Remove(key);
                }
            }
        }

        private T Store(TKey key, T result, CancellationToken token) {
            lock (_gate) {
                token.ThrowIfCancellationRequested();
                return _recent.GetOrAdd(key, _ => result);
            }
        }
    }
}
