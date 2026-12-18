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
    private Seq<Seq<int>> _expected;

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
        _expected = toSeq(regions.Select(region => region switch {
            BoundingBox query => Matching(box => BoundingBox.Intersection(box, query).IsValid),
            Sphere query => Matching(box => box.MinimumDistanceTo(query.Center) <= query.Radius),
        })).Strict();

        Seq<int> Matching(Func<BoundingBox, bool> overlaps)
            => toSeq(from box in boxes.Index()
                     where overlaps(box.Item)
                     select box.Index).Strict();
    }

    [Benchmark]
    public Seq<Seq<int>> Within() => RhinoBenchHost.Run(DigestValidator.Required(_search));

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.RequireEqual(nameof(Within), _expected, Within().Map(static row => toSeq(row.Order()).Strict()).Strict());
}
