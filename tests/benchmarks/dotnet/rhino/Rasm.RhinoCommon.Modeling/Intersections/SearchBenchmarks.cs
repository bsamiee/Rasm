using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SearchRegime {
    Box = 0,
    Sphere = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SearchCase(string Name, int Elements, SearchRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class SearchBenchmarks {
    private const int Queries = 5_000;
    private const int SampleQueries = 32;
    private static readonly ImmutableArray<int> s_sizes = [1_000, 100_000];
    private Seq<BoundingBox> _elements = [];
    private Seq<SearchRegion> _regions = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public SearchCase Case { get; init; } = Cases().First();

    public static IEnumerable<SearchCase> Cases()
        => from elements in s_sizes
           from regime in Enum.GetValues<SearchRegime>()
           select new SearchCase(string.Create(CultureInfo.InvariantCulture, $"{elements}-{JsonNamingPolicy.KebabCaseLower.ConvertName(regime.ToString())}"), elements, regime);

    [GlobalSetup]
    public void Prepare() {
        _elements = toSeq(DeterministicFixtures.CreateBoundingBoxes(Case.Elements, spread: 400d, minSize: 0.3d, maxSize: 12d, seed: 318u));
        _regions = toSeq(new DeterministicLcg(320u).Generate(Queries, (rng, _) => {
            (Point3d center, DeterministicLcg s1) = rng.NextPoint(400d);
            (double reach, DeterministicLcg s2) = s1.NextRange(5d, 25d);
            return (Case.Regime switch {
                SearchRegime.Box => (SearchRegion)new BoundingBox(center - new Vector3d(reach, reach, reach), center + new Vector3d(reach, reach, reach)),
                SearchRegime.Sphere => (SearchRegion)new Sphere(center, reach),
            }, s2);
        }).Items);
        Seq<Seq<int>> found = Within();
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(found));
        Seq<(int Index, Seq<int> Hits)> samples = toSeq(
            from sample in Enumerable.Range(0, SampleQueries)
            let index = sample * Queries / SampleQueries
            let region = _regions[index]
            select (index, toSeq(from item in _elements.Index()
                                 where region switch {
                                     BoundingBox query => BoundingBox.Intersection(item.Item, query).IsValid,
                                     Sphere query => item.Item.MinimumDistanceTo(query.Center) <= query.Radius,
                                 }
                                 select item.Index).Strict())).Strict();
        DigestValidator.Require(Case.Name, samples.Exists(static sample => !sample.Hits.IsEmpty));
        samples.Iter(sample => DigestValidator.RequireEqual(
            string.Create(CultureInfo.InvariantCulture, $"{Case.Name} query {sample.Index}"), sample.Hits, toSeq(found[sample.Index].Order())));
    }

    [Benchmark]
    public Seq<Seq<int>> Within() => RhinoBenchHost.Run(Search.Within(_elements, _regions));

    [Benchmark]
    public int Overlaps() => RhinoBenchHost.Run(Search.Overlaps(new Sets<BoundingBox>.Within(_elements), ModelingFixtures.Tolerances.Absolute)).Count;

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, Digest(Within()));

    private ulong Digest(Seq<Seq<int>> found) {
        DigestValidator.Require(Case.Name, found.Count == Queries && found.ForAll(hits => hits.ForAll(index => index >= 0 && index < Case.Elements)));
        return DigestValidator.HashSpan([.. found.Map(static hits => hits.Count), .. found.Bind(static hits => toSeq(hits.Order()))]);
    }
}
