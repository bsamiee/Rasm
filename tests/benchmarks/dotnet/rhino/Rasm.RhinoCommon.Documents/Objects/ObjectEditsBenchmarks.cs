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
    private ImmutableArray<Point3d> _baseStarts;
    private IO<Committed<Seq<Guid>>>? _forward;
    private IO<Committed<Seq<Guid>>>? _backward;
    private Committed<Seq<Guid>>? _last;
    private bool _toBackward;

    [Params(512, 2_048, 8_192)]
    public int Objects { get; init; }

    [ParamsAllValues]
    public ObjectCommitKind Kind { get; init; }

    [GlobalSetup]
    public void Prepare() {
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        try {
            (_layerA, _layerB, _ids, _baseStarts) = RhinoBenchHost.OnMainThread(() => {
                int first = document.Layers.Add("BatchA", Color.SteelBlue);
                int second = document.Layers.Add("BatchB", Color.DarkOrange);
                using ObjectAttributes attributes = new() { LayerIndex = first };
                ImmutableArray<(Guid Id, Point3d Start)> placed = new DeterministicLcg(381u).Generate(Objects, (rng, index) => {
                    (Point3d start, DeterministicLcg next) = rng.NextPoint(50d);
                    Guid id = document.Objects.AddLine(start, start + new Vector3d(2d + index % 5, 1d, 0d), attributes);
                    DigestValidator.Require(nameof(Commit), id != Guid.Empty);
                    return ((id, start), next);
                }).Items;
                ImmutableArray<Point3d> starts = [.. placed.Select(static row => row.Start)];
                return (first, second, toSeq(placed.Select(static row => row.Id)).Strict(), starts);
            });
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
        (Vector3d shift, int layer) = _toBackward ? (Vector3d.YAxis, _layerB) : (Vector3d.Zero, _layerA);
        DigestValidator.Require(nameof(Commit), committed.Recording is Recording.Own && committed.Value.Count == Objects && committed.Value == _ids
            && RhinoBenchHost.OnMainThread(() => Kind switch {
                ObjectCommitKind.TransformCurves => _ids.Index().All(row =>
                    document.Objects.FindId(row.Item) is CurveObject curve
                    && curve.CurveGeometry.PointAtStart.DistanceTo(_baseStarts[row.Index] + shift) <= 1e-9d),
                ObjectCommitKind.AssignLayers => _ids.All(id =>
                    document.Objects.FindId(id) is { } found && found.Attributes.LayerIndex == layer),
            }));
        _ = RhinoBenchHost.Run(UndoRecords.Purge(document, new UndoPurge.Records { PurgeDeletedObjects = true }));
    }

    [GlobalCleanup]
    public void Close() => ignore(Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument));
}
