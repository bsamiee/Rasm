using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Benchmarks.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class BakeBenchmarks {
    private RhinoBenchHost.Scope? _scope;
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

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const int Bays = 64;
        _anchors = new DeterministicLcg(361u).Generate(Anchors, static (rng, index) => {
            (double inset, DeterministicLcg next) = rng.NextRange(-0.02d, 0.02d);
            return (new Point3d(index % Bays * 1.5d, inset, index / Bays * 3.6d), next);
        }).Items;
        _shifted = [.. _anchors.Select(static point => point + Vector3d.YAxis)];
        _scope = RhinoBenchHost.OpenSession(Cancellation, Grasshopper2BenchPlugIn.Loaded >> RhinoBenchHost.HeadlessDocument, (document, cancellation) => {
            Bake first = Bake.Named(nameof(Anchors), Garden.TreeFromList(_shifted));
            Bake revision = first with { Values = Garden.TreeFromList(_anchors) };
            _document = document;
            _ = RhinoBenchHost.Run(IO.lift(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: UnrelatedCurves))).OnMainThread, cancellation);
            _original = RhinoBenchHost.Run(first.Into(document), cancellation);
            _toRevision = revision.Into(document);
            _toFirst = first.Into(document);
            _useFirst = false;
            _ = Update(cancellation);
            ValidateAndPurge(cancellation);
            _ = Update(cancellation);
            ValidateAndPurge(cancellation);
        }).Scope;
    }

    [Benchmark]
    public Seq<Guid> Update() => Update(DigestValidator.Required(_scope).Token);

    private Seq<Guid> Update(CancellationToken cancellation) {
        IO<Seq<Guid>> step = _useFirst ? DigestValidator.Required(_toFirst) : DigestValidator.Required(_toRevision);
        _written = RhinoBenchHost.Run(step, cancellation);
        _useFirst = !_useFirst;
        return _written;
    }

    [IterationCleanup]
    public void Cleanup() {
        CancellationToken cancellation = DigestValidator.Required(_scope).Token;
        if (!cancellation.IsCancellationRequested)
            ValidateAndPurge(cancellation);
    }

    [GlobalCleanup]
    public void Close() => RhinoBenchHost.CloseSession(ref _scope);

    private void ValidateAndPurge(CancellationToken cancellation) {
        RhinoDoc document = DigestValidator.Required(_document);
        ImmutableArray<Point3d> expected = _useFirst ? _anchors : _shifted;
        DigestValidator.Require(nameof(Update), _written.Count == Anchors && _written == _original
            && RhinoBenchHost.Run(IO.lift(() => _written.Index().All(row =>
                document.Objects.FindId(row.Item) is PointObject point && point.PointGeometry.Location == expected[row.Index])).OnMainThread, cancellation));
        _ = RhinoBenchHost.Run(UndoRecords.Purge(document, new UndoPurge.Records { PurgeDeletedObjects = true }), cancellation);
    }
}
