using System.Drawing;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ObjectCommitKind {
    TransformCurves = 0,
    AssignLayers = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Objects")]
public class ObjectEditsBenchmarks {
    private RhinoDoc? _document;
    private int _layerA;
    private int _layerB;
    private Seq<Guid> _ids;
    private Seq<(Guid Id, Line Baseline)> _edited;
    private Option<(Guid Id, Line Baseline)> _untouched;
    private IO<Committed<Seq<Guid>>>? _forward;
    private IO<Committed<Seq<Guid>>>? _backward;
    private Committed<Seq<Guid>>? _last;
    private bool _toBackward;

    [Params(1_000, 4_000, 16_000, 64_000)]
    public int Objects { get; init; }

    [Params(10, 1_000)]
    public int Edits { get; init; }

    [ParamsAllValues]
    public ObjectCommitKind Kind { get; init; }

    [GlobalSetup]
    public void Prepare() {
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        try {
            (_layerA, _layerB, _edited, _untouched) = RhinoBenchHost.OnMainThread(() => {
                document.UndoRecordingEnabled = false;
                int first = document.Layers.Add("BatchA", Color.SteelBlue);
                int second = document.Layers.Add("BatchB", Color.DarkOrange);
                DigestValidator.Require(nameof(Commit), first >= 0 && second >= 0);
                using ObjectAttributes attributes = new() { LayerIndex = first };
                ImmutableArray<(Guid Id, Line Baseline)> placed = new DeterministicLcg(381u).Generate(Objects, (rng, index) => {
                    (Point3d start, DeterministicLcg next) = rng.NextPoint(50d);
                    Line line = new(start, start + new Vector3d(2d + index % 5, 1d, 0d));
                    Guid id = document.Objects.AddLine(line, attributes);
                    DigestValidator.Require(nameof(Commit), id != Guid.Empty);
                    return ((id, line), next);
                }).Items;
                document.UndoRecordingEnabled = true;
                int stride = Objects / Edits;
                return (first, second, toSeq(Enumerable.Range(0, Edits).Select(index => placed[index * stride])).Strict(),
                    stride > 1 ? Some(placed[1]) : None);
            });
            _ids = _edited.Map(static row => row.Id).Strict();
            ObjectTarget target = new ObjectTarget.Ids(_ids);
            Transform shiftForward = Transform.Translation(Vector3d.YAxis);
            Transform shiftBackward = Transform.Translation(-Vector3d.YAxis);
            (_forward, _backward) = Kind switch {
                ObjectCommitKind.TransformCurves => (
                    Commits.Commit(document, "Shift forward", ObjectEdits.Edit<Curve>(document, target, _ => [Step.Transformed<Curve>(shiftForward)]), new Redraw.Silent()),
                    Commits.Commit(document, "Shift backward", ObjectEdits.Edit<Curve>(document, target, _ => [Step.Transformed<Curve>(shiftBackward)]), new Redraw.Silent())),
                ObjectCommitKind.AssignLayers => (
                    Commits.Commit(document, "Assign layer B",
                        ObjectEdits.Attributes(document, target, _ => [
                            Step.Set<ObjectAttributes, int>(static a => a.LayerIndex, static (a, layer) => a.LayerIndex = layer, _layerB),
                        ]),
                        new Redraw.Silent()),
                    Commits.Commit(document, "Assign layer A",
                        ObjectEdits.Attributes(document, target, _ => [
                            Step.Set<ObjectAttributes, int>(static a => a.LayerIndex, static (a, layer) => a.LayerIndex = layer, _layerA),
                        ]),
                        new Redraw.Silent())),
            };
            _toBackward = false;
            _ = Commit();
            Cleanup();
            _ = Commit();
            Cleanup();
        } catch {
            _ = Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument);
            throw;
        }
    }

    [Benchmark]
    public Committed<Seq<Guid>> Commit() {
        IO<Committed<Seq<Guid>>> step = _toBackward ? DigestValidator.Required(_backward) : DigestValidator.Required(_forward);
        _toBackward = !_toBackward;
        return _last = RhinoBenchHost.Run(step);
    }

    [IterationCleanup]
    public void Cleanup() {
        RhinoDoc document = DigestValidator.Required(_document);
        Committed<Seq<Guid>> committed = DigestValidator.Required(_last);
        Vector3d shift = _toBackward && Kind is ObjectCommitKind.TransformCurves ? Vector3d.YAxis : Vector3d.Zero;
        int layer = _toBackward && Kind is ObjectCommitKind.AssignLayers ? _layerB : _layerA;
        DigestValidator.Require(nameof(Commit), committed.Recording is Recording.Own && committed.Value == _ids
            && RhinoBenchHost.OnMainThread(() => _edited.ForAll(row => Matches(row, shift, layer))
                && _untouched.ForAll(row => Matches(row, Vector3d.Zero, _layerA))));
        _ = RhinoBenchHost.Run(UndoRecords.Purge(document, new UndoPurge.Records { PurgeDeletedObjects = true }));

        bool Matches((Guid Id, Line Baseline) row, Vector3d offset, int expectedLayer)
            => document.Objects.FindId(row.Id) is CurveObject curve
            && curve.Attributes.LayerIndex == expectedLayer
            && curve.CurveGeometry is { } geometry
            && geometry.PointAtStart.DistanceTo(row.Baseline.From + offset) <= 1e-9d
            && geometry.PointAtEnd.DistanceTo(row.Baseline.To + offset) <= 1e-9d;
    }

    [GlobalCleanup]
    public void Close() => ignore(Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument));
}
