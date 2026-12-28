using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Benchmarks.Solutions;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class BakeBenchmarks {
    private sealed record Revision(ImmutableArray<Point3d> Points, IO<Seq<Guid>> Write);
    private sealed record BakeCase(RhinoDoc Document, Seq<Guid> Original, Revision Initial, Revision Shifted);

    private RhinoBenchHost.Scope? _scope;
    private BakeCase? _case;
    private (Revision Revision, Seq<Guid> Ids)? _last;

    [Params(512, 2_048, 8_192)]
    public int Anchors { get; init; }

    [Params(0, 8_192)]
    public int UnrelatedCurves { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _last = null;
        (_case, _scope) = RhinoBenchHost.OpenSession(
            from document in GrasshopperHost.Loaded >> RhinoBenchHost.HeadlessDocument
            from populated in IO.lift(environment => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: UnrelatedCurves), environment.Token)).OnMainThread
            let revisions = Revisions(document)
            from original in revisions.Initial.Write
            let fixture = new BakeCase(document, original, revisions.Initial, revisions.Shifted)
            from shifted in revisions.Shifted.Write
            from checkedShift in Validated(fixture, revisions.Shifted, shifted)
            from restored in revisions.Initial.Write
            from checkedRestore in Validated(fixture, revisions.Initial, restored)
            select fixture,
            cancellationToken: Cancellation);
    }

    private (Revision Initial, Revision Shifted) Revisions(RhinoDoc document) {
        const int Bays = 64;
        ImmutableArray<Point3d> anchors = new DeterministicLcg(361u).Generate(Anchors, static (rng, index) => {
            (double inset, DeterministicLcg next) = rng.NextRange(-0.02d, 0.02d);
            return (new Point3d(index % Bays * 1.5d, inset, index / Bays * 3.6d), next);
        }).Items;
        ImmutableArray<Point3d> shifted = [.. anchors.Select(static point => point + Vector3d.YAxis)];
        Bake initial = Bake.Named(nameof(Anchors), Garden.TreeFromList(anchors));
        Bake moved = initial with { Values = Garden.TreeFromList(shifted) };
        return (new(anchors, initial.Into(document).Map(static baked => baked.Objects)), new(shifted, moved.Into(document).Map(static baked => baked.Objects)));
    }

    [Benchmark]
    public Seq<Guid> Update() {
        BakeCase fixture = DigestValidator.Required(_case);
        Revision revision = ReferenceEquals(_last?.Revision, fixture.Shifted) ? fixture.Initial : fixture.Shifted;
        Seq<Guid> ids = DigestValidator.Required(_scope).Run(revision.Write);
        _last = (revision, ids);
        return ids;
    }

    [IterationCleanup]
    public void Cleanup()
        => _ = _scope is { Token.IsCancellationRequested: false } scope && _last is { } latest
            ? scope.Run(Validated(DigestValidator.Required(_case), latest.Revision, latest.Ids)) : unit;

    [GlobalCleanup]
    public void Close() => RhinoBenchHost.CloseSession(ref _scope);

    private static IO<Unit> Validated(BakeCase fixture, Revision revision, Seq<Guid> ids)
        => IO.lift(() => {
            DigestValidator.Require("Bake updated the existing anchor identities", ids.Count == revision.Points.Length && ids == fixture.Original);
            DigestValidator.Require("Rhino contains the revised anchor points", ids.Index().All(row =>
                fixture.Document.Objects.FindId(row.Item) is PointObject point && point.PointGeometry.Location == revision.Points[row.Index]));
        }).OnMainThread >> UndoRecords.Purge(fixture.Document, new UndoPurge.Records { PurgeDeletedObjects = true }).Map(unit);
}
