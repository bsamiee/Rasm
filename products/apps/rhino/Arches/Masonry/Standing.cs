using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Profiles;
using Arches.Viewport;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing.Quantities;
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
    private Standing(ThrustAssessment assessment, MasonryRing ring, RingSection section, Section input) {
        Weight = Complex.Abs(ring.Resultant) / Complex.Abs(input.Gravity);
        (Line, LeastWithin, PushRange) = assessment switch {
            ThrustAssessment.Compression held => (held.Line, Some(held.Band), Some((held.Least.Thrust / Weight, held.Greatest.Map(high => high.Thrust / Weight)))),
            ThrustAssessment.Departure held => (held.Trial, None, None),
        };
        Fill = input.Fill.Filter(_ => ring.Blocks.Exists(static loads => loads.Count > 1));
        Mortared = section.Ring is { Joint: > 0d, Count: > 1 };
        SafetyFactor = assessment.SafetyFactor;
        Beds = Line.Joints.Map((joint, ordinal) => new Bed(ordinal, joint, joint.Governing(),
            s_pressure.Find(row => Line.Contains(joint, row.Band)).Map(static row => row.Pressure).IfNone(BedPressure.Departure), Line.Joints.Count - 1)).Strict();
        Limiting = LeastWithin.IsSome ? Beds.Max(static bed => bed.Pressure) : BedPressure.Departure;
        _band = new(() => MiddleThird(section));
        _traces = new(() => LeastWithin.IsSome ? Traced(Line, Beds) : Seq((BedPressure.Departure, Line.Polygon.Vertices)));
        _stationing = new(() =>
            from path in StationedPolyline.Validated(Line.Polygon.Vertices).ToOption()
            from crown in path.Closest(new Complex(0d, section.Shape.Profile.Rise))
            select (path, crown.Station));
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

    private static readonly Seq<(ThrustBand Band, BedPressure Pressure)> s_pressure =
        [(ThrustBand.MiddleThird, BedPressure.Central), (ThrustBand.Create(0.9d), BedPressure.Eccentric), (ThrustBand.Ring, BedPressure.Edge)];
    private static readonly Seq<ThrustBand> s_bands = s_pressure.Map(static row => row.Band).Strict();

    private sealed record Section(ArchShape Shape, ArchRing Ring, Option<WallFill> Fill, Complex Gravity, bool UnsupportedWall);

    public static Atom<long> Updated { get; } = Atom(0L);

    private static readonly ConditionalWeakTable<Arch, Lazy<Option<Section>>> s_inputs = [];
    private static readonly Computations<Section, Fin<Standing>> s_solved = new(new SemaphoreSlim(int.Max(1, Environment.ProcessorCount - 1)),
        static (section, token) => Try.lift(() => Analyze(section, token)).Run(),
        static () => ignore(Updated.Swap(static revision => revision + 1L)));

    private static Complex Gravity(Arch arch) => new(-arch.Span.Frame.XAxis.Z, -arch.Up.Z);

    public static bool HasOutOfPlaneGravity(Arch arch) => double.Abs(arch.Span.Frame.ZAxis.Z) > ArchProfile.Tolerance;

    private static Option<Section> Key(Arch arch)
        => s_inputs.GetValue(arch, static value => new(() => value.Section.Map(section => Input(value, section.Ring)))).Value;

    private static Fin<Standing> Missing => Fault.Of(ArchReason.Line, subject: null);

    public static IO<Fin<Standing>> Solve(Arch arch)
        => Key(arch).Map(s_solved.Load).IfNone(() => IO.pure(Missing));

    public static Option<Fin<Standing>> Known(Arch arch) => Key(arch).Match(
        Some: s_solved.Known, None: static () => Some(Missing));

    public static Widget Prepare(Arch arch) => Request(arch, static _ => Widget.Empty);

    public static Widget Request(Arch arch, Func<Fin<Standing>, Widget> draw, Func<Widget>? waiting = null)
        => Key(arch).Match(Some: section => s_solved.Draw(section, draw, waiting), None: () => draw(Missing));

    public static bool SameSection(Arch first, Arch second) => Key(first) == Key(second);

    private static Section Input(Arch arch, ArchRing ring) {
        Complex gravity = Gravity(arch);
        return new(arch.Shape, ring, arch.Wall.Filter(_ => Complex.Abs(gravity) > ArchProfile.Tolerance).Map(wall => wall.Fill(arch, gravity)),
            gravity, UnsupportedWall(arch));
    }

    private static bool UnsupportedWall(Arch arch) => arch.Wall.IsSome
        && (HasOutOfPlaneGravity(arch) || Gravity(arch).Imaginary >= -ArchProfile.Tolerance);

    private static Fin<Standing> Analyze(Section key, CancellationToken token)
        => from allowed in Fault.Unless(!key.UnsupportedWall, ArchReason.WallGravityOutsideSection, (object?)null)
           let section = new RingSection(key.Shape, key.Ring)
           from ring in section.Masonry(key.Fill, key.Gravity, token)
           from assessment in ring.Assess(s_bands, token)
           select new Standing(assessment, ring, section, key);

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? ArchReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? ArchReason.WallGravityOutsideSection.Message
            : error.IsType<GeometryReason.Unstable<int>>() ? "No compression-only line at the beds"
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

    private static readonly Computations<Seq<Section>, Seq<Landmark>> s_thinnest = new(new SemaphoreSlim(1),
        static (section, token) => Try.lift(() => Thinnest(section, token)).Run().IfFail(Seq<Landmark>()), static () => { });

    public static IO<Seq<Landmark>> Places(ArchState state)
        => Family(state).Map(s_thinnest.Load).IfNone(() => IO.pure(Seq<Landmark>())).Map(marks => Sized(state, marks));

    public static Seq<Landmark> KnownPlaces(ArchState state)
        => Family(state).Bind(s_thinnest.Known).Map(marks => Sized(state, marks)).IfNone([]);

    public static Widget PreparePlaces(ArchState state)
        => Family(state).Map(static section => s_thinnest.Draw(section, static _ => Widget.Empty)).IfNone(Widget.Empty);

    private static Seq<Landmark> Sized(ArchState state, Seq<Landmark> marks) => marks.Map(mark => mark with { At = mark.At * state.Span }).Strict();

    private static Option<Seq<Section>> Family(ArchState state)
        => from current in Families(state.Arch, state.Stone)
           from placed in ReferenceEquals(state.Arch, state.Placed) ? Some(current) : Families(state.Placed, state.Stone)
           where current == placed
           select current;

    private static Option<Seq<Section>> Families(Arch arch, ArchRing stone)
        => arch.Bays.ToOption().Filter(bays => bays.ForAll(bay => !HasOutOfPlaneGravity(bay) && !UnsupportedWall(bay)
            && Complex.Abs(Gravity(bay)) > ArchProfile.Tolerance)).Map(bays => toSeq(bays.Map(bay => {
                ArchRing ring = bay.Ring.IfNone(stone);
                return Input(bay, ring.Facing() with { Crown = 1d, Joint = ring.Joint / bay.Length });
            }).Distinct()).Strict());

    private static Seq<Landmark> Thinnest(Seq<Section> bays, CancellationToken token) {
        Seq<(Option<double> Standing, Option<double> Central)> limits = bays.Map(bay => Limits(bay, token)).Strict();
        return (Shared(static bay => bay.Standing).Map(static crown => new Landmark(crown, "Thinnest that stands")).ToSeq()
            + Shared(static bay => bay.Central).Map(static crown => new Landmark(crown, "Middle third")).ToSeq()).Strict();

        Option<double> Shared(Func<(Option<double> Standing, Option<double> Central), Option<double>> read)
            => limits.Traverse(read).As().Bind(static values => values.Head.Map(_ => values.Max()));
    }

    private static (Option<double> Standing, Option<double> Central) Limits(Section key, CancellationToken token) {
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
        return (standing.Filter(static crown => crown < 0.5d), third);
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

        internal IO<T> Load(TKey key) => IO.liftAsync(env => ReadAsync(key, env.Token));

        internal Widget Draw(TKey key, Func<T, Widget> draw, Func<Widget>? waiting = null)
            => Widget.Deferred(key, Load(key), draw, Known(key), waiting);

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
                if (flight?.Leave() is true && _running.TryGetValue(key, out Flight? current) && current == flight) {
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
