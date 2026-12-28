using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class SearchBenchmarks {
    private const int Queries = 512;

    private IO<Seq<Seq<int>>>? _search;
    private Seq<Seq<int>> _expected;

    [Params(1_024, 4_096, 16_384, 65_536)]
    public int Elements { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<BoundingBox> boxes = toSeq(DeterministicFixtures.CreateBoundingBoxes(Elements));
        Random random = new(320);
        Seq<SearchRegion> regions = toSeq(Enumerable.Range(0, Queries)).Map(SearchRegion (index) => {
            Point3d center = boxes[index * Elements / Queries].Center;
            double reach = double.Lerp(5d, 25d, random.NextDouble());
            Vector3d radius = new(reach, reach, reach);
            return new BoundingBox(center - radius, center + radius);
        }).Strict();
        _search = Search.Within(boxes, regions);
        _expected = regions.Map(region => region switch {
            BoundingBox query => Matching(box => BoundingBox.Intersection(box, query).IsValid),
            Sphere query => Matching(box => box.MinimumDistanceTo(query.Center) <= query.Radius),
        }).Strict();

        Seq<int> Matching(Func<BoundingBox, bool> overlaps)
            => toSeq(from box in boxes.Index()
                     where overlaps(box.Item)
                     select box.Index).Strict();
    }

    [Benchmark]
    public Seq<Seq<int>> Within() => RhinoBenchHost.Run(DigestValidator.Required(_search), Cancellation);

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.RequireEqual(nameof(Within), _expected, Within().Map(static row => toSeq(row.Order()).Strict()).Strict());
}
