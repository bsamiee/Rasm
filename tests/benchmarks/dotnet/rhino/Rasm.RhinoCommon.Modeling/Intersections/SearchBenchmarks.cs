using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SearchVolume {
    Box = 0,
    Sphere = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class SearchBenchmarks {
    private const int Queries = 512;

    private IO<Seq<Seq<int>>>? _search;
    private ulong _expected;

    [Params(1_024, 4_096, 16_384, 65_536)]
    public int Elements { get; init; }

    [ParamsAllValues]
    public SearchVolume Volume { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<BoundingBox> boxes = toSeq(DeterministicFixtures.CreateBoundingBoxes(Elements));
        ImmutableArray<SearchRegion> regions = new DeterministicLcg(320u).Generate<SearchRegion>(Queries, (rng, index) => {
            Point3d center = boxes[index * Elements / Queries].Center;
            (double reach, DeterministicLcg next) = rng.NextRange(5d, 25d);
            Vector3d radius = new(reach, reach, reach);
            return (Volume switch {
                SearchVolume.Box => new BoundingBox(center - radius, center + radius),
                SearchVolume.Sphere => new Sphere(center, reach),
            }, next);
        }).Items;
        _search = Search.Within(boxes, toSeq(regions));
        Seq<Seq<int>> hits = Within();
        DigestValidator.Require(nameof(Within), hits.Count == Queries && hits.ForAll(static row => !row.IsEmpty));
        toSeq(Range(0, 16)).Iter(sample => {
            int index = sample * Queries / 16;
            Seq<int> expected = toSeq(from box in boxes.Index()
                                      where regions[index] switch {
                                          BoundingBox query => BoundingBox.Intersection(box.Item, query).IsValid,
                                          Sphere query => box.Item.MinimumDistanceTo(query.Center) <= query.Radius,
                                      }
                                      select box.Index).Strict();
            DigestValidator.RequireEqual(nameof(Within), expected, toSeq(hits[index].Order()));
        });
        _expected = Digest(hits);
    }

    [Benchmark]
    public Seq<Seq<int>> Within() => RhinoBenchHost.Run(DigestValidator.Required(_search));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Within), _expected, Digest(Within()));

    private static ulong Digest(Seq<Seq<int>> hits)
        => DigestValidator.RequireNonZeroDigest(
            nameof(Within),
            DigestValidator.HashSpan<int>([.. hits.Map(static row => row.Count), .. hits.Bind(static row => toSeq(row.Order()))]));
}
