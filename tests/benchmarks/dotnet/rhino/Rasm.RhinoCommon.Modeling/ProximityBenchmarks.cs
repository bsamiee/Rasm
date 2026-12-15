using System.Collections.Generic;
using System.Globalization;
using System.Runtime.Versioning;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ProximityRegime {
    Open = 0,
    Bounded = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ProximityCase(string Name, int Divisions, ProximityRegime Regime) {
    public const double Gap = 3d;

    public Option<double> Limit => Regime switch {
        ProximityRegime.Open => None,
        ProximityRegime.Bounded => Some(Gap),
    };

    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class ProximityBenchmarks {
    private const int Queries = 1_000;
    private Mesh? _lower;
    private Mesh? _upper;
    private Mesh? _solid;
    private Interior? _interior;
    private ImmutableArray<Point3d> _queries = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ProximityCase Case { get; init; } = Cases().First();

    public static IEnumerable<ProximityCase> Cases()
        => from divisions in ModelingFixtures.GridDivisions
           from regime in toSeq(Enum.GetValues<ProximityRegime>())
           select new ProximityCase(string.Create(CultureInfo.InvariantCulture, $"grid{divisions}-{JsonNamingPolicy.KebabCaseLower.ConvertName(regime.ToString())}"), divisions, regime);

    [GlobalSetup(Target = nameof(Nearest))]
    public void PrepareNearest() {
        Built();
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, BitConverter.DoubleToUInt64Bits(Nearest()));
    }

    [GlobalSetup(Target = nameof(Contains))]
    public void PrepareContains() {
        Built();
        _solid = Mesh.CreateFromBox(new BoundingBox(10d, 10d, 0d, 50d, 50d, 2d * ProximityCase.Gap), Case.Divisions, Case.Divisions, Case.Divisions);
        _interior = Interior.Closed.Validated(_solid).ThrowIfFail();
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, (ulong)Contains());
        DigestValidator.RequireEqual(Case.Name, _queries.Count(static at => at is { X: > 10d and < 50d, Y: > 10d and < 50d }), Contains());
    }

    [GlobalSetup(Target = nameof(Between))]
    [SupportedOSPlatform("macos")]
    public void PrepareBetween() {
        Built();
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Between()));
    }

    [Benchmark(OperationsPerInvoke = Queries)]
    public double Nearest()
        => _queries.Sum(query => Closest.Foot(ProceduralFixtures.Required(_lower), query, Case.Limit).ThrowIfFail()
            .Match(Some: found => query.DistanceTo(found.Point), None: static () => 0d));

    [Benchmark(OperationsPerInvoke = Queries)]
    public int Contains() => _queries.Count(query => ProceduralFixtures.Required(_interior).Contains(ModelingFixtures.Tolerances, query).ThrowIfFail() is PointContainment.Inside);

    [Benchmark]
    [BenchmarkCategory("macOS", CpuCounterDiagnoser.ProcessCounters)]
    [SupportedOSPlatform("macos")]
    public Option<ClosestPair> Between()
        => RhinoBenchHost.Run(new Closest.ToMesh(ProceduralFixtures.Required(_upper)) { Within = Case.Limit }.Run(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_lower)));

    [GlobalCleanup(Target = nameof(Nearest))]
    public void VerifyNearest() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, BitConverter.DoubleToUInt64Bits(Nearest()));
        } finally {
            Released();
        }
    }

    [GlobalCleanup(Target = nameof(Contains))]
    public void VerifyContains() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, (ulong)Contains());
        } finally {
            Released();
        }
    }

    [GlobalCleanup(Target = nameof(Between))]
    [SupportedOSPlatform("macos")]
    public void VerifyBetween() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Between()));
        } finally {
            Released();
        }
    }

    private void Built() {
        (_lower, _upper) = ModelingFixtures.Grids(Case.Divisions, ProximityCase.Gap, seed: 321u);
        _queries = new DeterministicLcg(324u).Generate(Queries, static (rng, _) => {
            (double x, DeterministicLcg s1) = rng.NextRange(0d, 60d);
            (double y, DeterministicLcg s2) = s1.NextRange(0d, 60d);
            return (new Point3d(x, y, ProximityCase.Gap), s2);
        }).Items;
    }

    private void Released() {
        _lower?.Dispose();
        _upper?.Dispose();
        _solid?.Dispose();
    }

    private static ulong Digest(Option<ClosestPair> found)
        => found.Filter(static pair => pair.OnSubject.Point.DistanceTo(pair.OnOther.Point) is > 0d and < ProximityCase.Gap)
            .Map(static pair => DigestValidator.HashSpan([pair.OnSubject.Point, pair.OnOther.Point]))
            .IfNone(static () => throw new InvalidDataException("Panels a gap apart found no closest pair inside it."));
}
