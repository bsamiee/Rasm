using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Documents;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Benchmarks.Documents;

[BenchmarkCategory("Documents")]
public class BakeBenchmarks {
    private Bake? _first;
    private Bake? _revision;
    private ImmutableArray<Point3d> _anchors;
    private RhinoDoc? _document;
    private IO<Seq<Guid>>? _update;
    private Seq<Guid> _original;
    private Seq<Guid> _written;

    [Params(2_048, 8_192)]
    public int Anchors { get; init; }

    [Params(0, 8_192)]
    public int UnrelatedCurves { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        const int Bays = 64;
        _anchors = new DeterministicLcg(361u).Generate(Anchors, static (rng, index) => {
            (double inset, DeterministicLcg next) = rng.NextRange(-0.02d, 0.02d);
            return (new Point3d(index % Bays * 1.5d, inset, index / Bays * 3.6d), next);
        }).Items;
        _first = Bake.Named(nameof(Anchors), Garden.TreeFromList(_anchors.Select(static point => point + Vector3d.YAxis).ToArray()));
        _revision = _first with { Values = Garden.TreeFromList(_anchors) };
    }

    [IterationSetup]
    public void Populate() {
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        try {
            _ = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: UnrelatedCurves)));
            _original = RhinoBenchHost.Run(DigestValidator.Required(_first).Into(document));
            _update = DigestValidator.Required(_revision).Into(document);
        } catch {
            _ = RhinoBenchHost.CloseDocument(document);
            throw;
        }
    }

    [Benchmark]
    public Seq<Guid> Update() => _written = RhinoBenchHost.Run(DigestValidator.Required(_update));

    [IterationCleanup]
    public void Verify() {
        RhinoDoc document = DigestValidator.Required(_document);
        try {
            DigestValidator.Require(nameof(Update), _written.Count == Anchors && _written == _original
                && RhinoBenchHost.OnMainThread(() => _written.Index().All(row =>
                    document.Objects.FindId(row.Item) is PointObject point && point.PointGeometry.Location == _anchors[row.Index])));
        } finally {
            _ = RhinoBenchHost.CloseDocument(document);
        }
    }
}
