using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Benchmarks.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class BakeBenchmarks {
    private ImmutableArray<Point3d> _anchors;
    private ImmutableArray<Point3d> _shifted;
    private RhinoDoc? _document;
    private IO<Seq<Guid>>? _toRevision;
    private IO<Seq<Guid>>? _toFirst;
    private Seq<Guid> _original;
    private Seq<Guid> _written;
    private bool _useFirst;

    [Params(512, 2_048, 8_192)]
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
        _shifted = [.. _anchors.Select(static point => point + Vector3d.YAxis)];
        Bake first = Bake.Named(nameof(Anchors), Garden.TreeFromList(_shifted));
        Bake revision = first with { Values = Garden.TreeFromList(_anchors) };
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        try {
            _ = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: UnrelatedCurves)));
            _original = RhinoBenchHost.Run(first.Into(document));
            _toRevision = revision.Into(document);
            _toFirst = first.Into(document);
            _useFirst = false;
            _ = Update();
            ValidateAndPurge();
            _ = Update();
            ValidateAndPurge();
        } catch {
            _ = RhinoBenchHost.CloseDocument(document);
            _document = null;
            throw;
        }
    }

    [Benchmark]
    public Seq<Guid> Update() {
        IO<Seq<Guid>> step = _useFirst ? DigestValidator.Required(_toFirst) : DigestValidator.Required(_toRevision);
        _useFirst = !_useFirst;
        return _written = RhinoBenchHost.Run(step);
    }

    [IterationCleanup]
    public void Cleanup() => ValidateAndPurge();

    [GlobalCleanup]
    public void Close() => ignore(Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument));

    private void ValidateAndPurge() {
        RhinoDoc document = DigestValidator.Required(_document);
        ImmutableArray<Point3d> expected = _useFirst ? _anchors : _shifted;
        DigestValidator.Require(nameof(Update), _written.Count == Anchors && _written == _original
            && RhinoBenchHost.OnMainThread(() => _written.Index().All(row =>
                document.Objects.FindId(row.Item) is PointObject point && point.PointGeometry.Location == expected[row.Index])));
        _ = RhinoBenchHost.Run(UndoRecords.Purge(document, new UndoPurge.Records { PurgeDeletedObjects = true }));
    }
}
