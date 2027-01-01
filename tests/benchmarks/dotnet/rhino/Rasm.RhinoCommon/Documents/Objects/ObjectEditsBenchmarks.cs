using System.Drawing;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Documents.Objects;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ObjectCommitKind {
    TransformCurves = 0,
    AssignLayers = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Objects")]
public class ObjectEditsBenchmarks : RhinoBenchmark {
    private sealed record Edit(IO<Committed<Seq<Guid>>> Apply, Vector3d Shift, int Layer);

    private RhinoDoc? _document;
    private int _layerA;
    private Seq<Guid> _ids;
    private Seq<(Guid Id, Line Baseline)> _edited;
    private Option<(Guid Id, Line Baseline)> _untouched;
    private Edit? _next;
    private Edit? _prior;
    private Committed<Seq<Guid>>? _last;

    [Params(1_000, 4_000, 16_000, 64_000)]
    public int Objects { get; init; }

    [Params(10, 1_000)]
    public int Edits { get; init; }

    [ParamsAllValues]
    public ObjectCommitKind Kind { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _ = Open(HeadlessDocument, (document, cancellation) => {
            _document = document;
            (_layerA, int layerB, _edited, _untouched) = Run(IO.lift(() => {
                int first = document.Layers.Add("BatchA", Color.SteelBlue);
                int second = document.Layers.Add("BatchB", Color.DarkOrange);
                DigestValidator.Require(nameof(Commit), first >= 0 && second >= 0);
                using ObjectAttributes attributes = new() { LayerIndex = first };
                Random random = new(381);
                ImmutableArray<(Guid Id, Line Baseline)> placed = [.. Enumerable.Range(0, Objects).Select(index => {
                    cancellation.ThrowIfCancellationRequested();
                    Point3d start = new(Drawn(), Drawn(), Drawn());
                    Line line = new(start, start + new Vector3d(2d + index % 5, 1d, 0d));
                    Guid id = document.Objects.AddLine(line, attributes);
                    DigestValidator.Require(nameof(Commit), id != Guid.Empty);
                    return (id, line);
                })];
                document.UndoRecordingEnabled = true;
                int stride = Objects / Edits;
                return (first, second, toSeq(Enumerable.Range(0, Edits).Select(index => placed[index * stride])).Strict(),
                    stride > 1 ? Some(placed[1]) : None);

                double Drawn() => double.Lerp(-50d, 50d, random.NextDouble());
            }).OnMainThread, cancellation);
            _ids = _edited.Map(static row => row.Id).Strict();
            ObjectTarget target = new ObjectTarget.Ids(_ids);
            (_next, _prior) = Kind switch {
                ObjectCommitKind.TransformCurves => (Shift("Shift forward", Vector3d.YAxis, Vector3d.YAxis), Shift("Shift backward", -Vector3d.YAxis, Vector3d.Zero)),
                ObjectCommitKind.AssignLayers => (Assign("Assign layer B", layerB), Assign("Assign layer A", _layerA)),
            };
            _ = Commit(cancellation);
            ValidateAndPurge(cancellation);
            _ = Commit(cancellation);
            ValidateAndPurge(cancellation);

            Edit Shift(string name, Vector3d by, Vector3d expected) {
                Transform move = Transform.Translation(by);
                return new(Commits.Record(document, name, ObjectEdits.Edit<Curve>(document, target, _ => [Step.Transformed<Curve>(move)]), new Redraw.Silent()), expected, _layerA);
            }

            Edit Assign(string name, int layer)
                => new(Commits.Record(document, name, ObjectEdits.Attributes(document, target, _ => [
                    Step.Set(static (ObjectAttributes a) => a.LayerIndex, layer),
                ]), new Redraw.Silent()), Vector3d.Zero, layer);
        });

    [Benchmark]
    public Committed<Seq<Guid>> Commit() => Commit(Cancellation);

    private Committed<Seq<Guid>> Commit(CancellationToken cancellation) {
        Committed<Seq<Guid>> committed = Run(DigestValidator.Required(_next).Apply, cancellation);
        (_next, _prior) = (_prior, _next);
        return _last = committed;
    }

    private void ValidateAndPurge(CancellationToken cancellation) {
        RhinoDoc document = DigestValidator.Required(_document);
        Committed<Seq<Guid>> committed = DigestValidator.Required(_last);
        Edit applied = DigestValidator.Required(_prior);
        DigestValidator.Require(nameof(Commit), committed.Recording is Recording.Own && committed.Value == _ids
            && Run(IO.lift(() => _edited.ForAll(row => Matches(row, applied.Shift, applied.Layer))
                && _untouched.ForAll(row => Matches(row, Vector3d.Zero, _layerA))).OnMainThread, cancellation));
        _ = Run(UndoRecords.Purge(document, new UndoPurge.Records { PurgeDeletedObjects = true }), cancellation);

        bool Matches((Guid Id, Line Baseline) row, Vector3d offset, int expectedLayer)
            => document.Objects.FindId(row.Id) is CurveObject curve
            && curve.Attributes.LayerIndex == expectedLayer
            && curve.CurveGeometry is { } geometry
            && geometry.PointAtStart.DistanceTo(row.Baseline.From + offset) <= 1e-9d
            && geometry.PointAtEnd.DistanceTo(row.Baseline.To + offset) <= 1e-9d;
    }

    [IterationCleanup]
    public void Cleanup() {
        if (!Cancellation.IsCancellationRequested)
            ValidateAndPurge(Cancellation);
    }

    [GlobalCleanup]
    public void Close() => CloseSession();
}
