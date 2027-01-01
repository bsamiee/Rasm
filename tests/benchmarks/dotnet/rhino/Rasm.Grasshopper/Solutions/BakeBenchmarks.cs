using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Benchmarks.Solutions;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class BakeBenchmarks : RhinoBenchmark {
    private sealed record Revision(ImmutableArray<Point3d> Points, IO<Seq<Guid>> Write);
    private sealed record BakeCase(RhinoDoc Document, Seq<Guid> Original, Revision Initial, Revision Shifted);

    private BakeCase? _case;
    private (Revision Revision, Seq<Guid> Ids)? _last;

    [Params(512, 2_048, 8_192)]
    public int Anchors { get; init; }

    [Params(0, 8_192)]
    public int UnrelatedCurves { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _last = null;
        _case = Open(
            from document in GrasshopperHost.Loaded >> HeadlessDocument
            from populated in IO.lift(environment => new SceneSpec(CurveCount: UnrelatedCurves).Populate(document, environment.Token)).OnMainThread
            let revisions = Revisions(document)
            from original in revisions.Initial.Write
            let fixture = new BakeCase(document, original, revisions.Initial, revisions.Shifted)
            from shifted in revisions.Shifted.Write
            from checkedShift in Validated(fixture, revisions.Shifted, shifted)
            from restored in revisions.Initial.Write
            from checkedRestore in Validated(fixture, revisions.Initial, restored)
            select fixture);
    }

    [Benchmark]
    public Seq<Guid> Update() {
        BakeCase fixture = DigestValidator.Required(_case);
        Revision revision = ReferenceEquals(_last?.Revision, fixture.Shifted) ? fixture.Initial : fixture.Shifted;
        Seq<Guid> ids = RunScoped(revision.Write);
        _last = (revision, ids);
        return ids;
    }

    private (Revision Initial, Revision Shifted) Revisions(RhinoDoc document) {
        const int Bays = 64;
        Random random = new(361);
        ImmutableArray<Point3d> anchors = [.. Enumerable.Range(0, Anchors).Select(index =>
            new Point3d(index % Bays * 1.5d, double.Lerp(-0.02d, 0.02d, random.NextDouble()), index / Bays * 3.6d))];
        ImmutableArray<Point3d> shifted = [.. anchors.Select(static point => point + Vector3d.YAxis)];
        Bake initial = Bake.Named(nameof(Anchors), Garden.TreeFromList(anchors));
        Bake moved = initial with { Values = Garden.TreeFromList(shifted) };
        return (new(anchors, initial.Into(document).Map(static baked => baked.Objects)), new(shifted, moved.Into(document).Map(static baked => baked.Objects)));
    }

    private static IO<Unit> Validated(BakeCase fixture, Revision revision, Seq<Guid> ids)
        => IO.lift(() => {
            DigestValidator.Require("Bake updated the existing anchor identities", ids.Count == revision.Points.Length && ids == fixture.Original);
            DigestValidator.Require("Rhino contains the revised anchor points", ids.Index().All(row =>
                fixture.Document.Objects.FindId(row.Item) is PointObject point && point.PointGeometry.Location == revision.Points[row.Index]));
        }).OnMainThread >> UndoRecords.Purge(fixture.Document, new UndoPurge.Records { PurgeDeletedObjects = true }).Map(unit);

    [IterationCleanup]
    public void Cleanup()
        => _ = IsActive && _last is { } latest
            ? RunScoped(Validated(DigestValidator.Required(_case), latest.Revision, latest.Ids)) : unit;

    [GlobalCleanup]
    public void Close() => CloseSession();
}
