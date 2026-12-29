using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Intersections;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class SpatialSearchBenchmarks {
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
        Seq<BoundingBox> regions = toSeq(Enumerable.Range(0, Queries)).Map(index => {
            Point3d center = boxes[index * Elements / Queries].Center;
            double reach = double.Lerp(5d, 25d, random.NextDouble());
            Vector3d radius = new(reach, reach, reach);
            return new BoundingBox(center - radius, center + radius);
        }).Strict();
        _search = SpatialSearch.Within(boxes, regions.Map(static Operand (region) => region).Strict());
        _expected = regions.Map(region => toSeq(
            from box in boxes.Index()
            where BoundingBox.Intersection(box.Item, region).IsValid
            select box.Index).Strict()).Strict();
    }

    [Benchmark]
    public Seq<Seq<int>> Within() => RhinoBenchHost.Run(DigestValidator.Required(_search), Cancellation);

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.RequireEqual(nameof(Within), _expected, Within().Map(static row => toSeq(row.Order()).Strict()).Strict());
}
