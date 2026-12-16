using System.Numerics;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RingLoading {
    SelfWeight = 0,
    EccentricPointLoad = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Masonry")]
public class MasonryRingBenchmarks {
    private MasonryRing? _ring;
    private ulong _expected;

    [Params(24, 72, 216)]
    public int Blocks { get; init; }

    [ParamsAllValues]
    public RingLoading Loading { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Inner = 0.85d;
        const double Outer = 1.15d;
        double sweep = double.Pi / Blocks;
        double measure = sweep * (Outer * Outer - Inner * Inner) / 2d;
        double reach = 2d / 3d * (Outer * Outer * Outer - Inner * Inner * Inner) / (Outer * Outer - Inner * Inner) * double.Sin(sweep / 2d) / (sweep / 2d);
        Seq<double> angles = toSeq(Generate.LinearSpaced(Blocks + 1, double.Pi, 0d));
        (int loadedBlock, _) = new DeterministicLcg(71u).NextInt(Blocks / 5, Blocks / 3);
        Seq<Seq<Load>> weights = angles.Zip(angles.Tail, static (first, second) => (first + second) / 2d).Map((angle, index) => {
            Load weight = Load.Weight(measure, Complex.FromPolarCoordinates(reach, angle), 1d).ThrowIfFail();
            return Loading is RingLoading.EccentricPointLoad && index == loadedBlock
                ? Seq(weight, Load.Weight(measure * Blocks / 8d, Complex.FromPolarCoordinates(Outer, angle), 1d).ThrowIfFail())
                : Seq(weight);
        }).Strict();
        _ring = MasonryRing.Validated(angles.Map(static angle => new Joint(Complex.FromPolarCoordinates(Inner, angle), Complex.FromPolarCoordinates(Outer, angle))),
            weights, 1e-9d).ThrowIfFail();
        (Option<ThrustLine> least, Option<ThrustLine> greatest) = SolveThrustRange();
        Seq<Load> allLoads = weights.Flatten().Strict();
        Complex gravity = allLoads.Fold(Complex.Zero, static (total, load) => total + load.Force);
        double loadMoment = allLoads.Sum(static load => Moment(load.At, load.Force));
        DigestValidator.Require(nameof(SolveThrustRange), least.Exists(low => greatest.Exists(high => low.Thrust > 0d && low.Thrust < high.Thrust)));
        Seq(least, greatest).Somes().Iter(line => {
            DigestValidator.Require(nameof(SolveThrustRange), line.Joints.Count == Blocks + 1 && line.Departures(ThrustBand.Ring).IsEmpty);
            DigestValidator.RequireFiniteInRange(nameof(SolveThrustRange), Complex.Abs(line.Polygon.Start.Force + line.Polygon.End.Force + gravity), 0d, 1e-9d);
            double netMoment = Moment(line.Polygon.Start.At, line.Polygon.Start.Force) + Moment(line.Polygon.End.At, line.Polygon.End.Force) + loadMoment;
            DigestValidator.RequireFiniteInRange(nameof(SolveThrustRange), double.Abs(netMoment), 0d, 1e-9d);
        });
        _expected = Digest((least, greatest));
    }

    [Benchmark]
    public (Option<ThrustLine> Least, Option<ThrustLine> Greatest) SolveThrustRange()
        => DigestValidator.Required(_ring).Range(CancellationToken.None, ThrustBand.Ring).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(SolveThrustRange), _expected, Digest(SolveThrustRange()));

    private static double Moment(Complex at, Complex force) => (Complex.Conjugate(at) * force).Imaginary;

    private static ulong Digest((Option<ThrustLine> Least, Option<ThrustLine> Greatest) range)
        => DigestValidator.HashSpan<double>([.. Seq(range.Least, range.Greatest).Somes().Bind(static line => line.Thrust.Cons(line.Joints.Map(static joint => joint.Eccentricity)))]);
}
