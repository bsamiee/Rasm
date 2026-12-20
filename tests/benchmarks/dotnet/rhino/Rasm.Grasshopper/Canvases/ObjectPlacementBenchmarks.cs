using BenchmarkDotNet.Attributes;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Benchmarks.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PlacementRegime {
    Tidy = 0,
    Layered = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class AffineStage : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6f0d3a52, 0x8c1b, 0x4f47, 0x9a, 0x5e, 0x2b, 0x7c, 0x41, 0xd8, 0xe9, 0x03), static (double value, double bias) => value * 1.01d + bias);
}

internal sealed class SumStage : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xb2e64c19, 0x3d7a, 0x4e05, 0x8f, 0x61, 0x9c, 0x0a, 0x57, 0xd2, 0xe4, 0xb8), static (Tree<double> values) => values.AllItems.Sum());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Canvases")]
public class ObjectPlacementBenchmarks {
    private sealed record PlacementCase(IO<Seq<(IDocumentObject Object, PointF Pivot)>> Arrange, HashMap<Guid, PointF> Expected);

    private const int Rows = 10;
    private RhinoBenchHost.Scope? _scope;
    private PlacementCase? _case;
    private Seq<(IDocumentObject Object, PointF Pivot)> _moves;

    [Params(3, 10, 32, 100)]
    public int Columns { get; init; }

    [ParamsAllValues]
    public PlacementRegime Layout { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _moves = [];
        Seq<ObjectPlacement> placements = Layout switch {
            PlacementRegime.Tidy => [new ObjectPlacement.Tidy()],
            PlacementRegime.Layered => [new ObjectPlacement.Layered()],
        };
        (_case, _scope) = RhinoBenchHost.OpenSession(
            from document in GrasshopperHost.Loaded >> GrasshopperHost.Inert
            let head = Hosting.Create<AffineStage, Component>().ThrowIfFail()
            let tail = Hosting.Create<SumStage, Component>().ThrowIfFail()
            let chains = toSeq(Range(0, Rows)).Map(_ => toSeq(Range(0, Columns)).Map(static _ => Hosting.Create<AffineStage, Component>().ThrowIfFail()).Strict()).Strict()
            let stages = Seq(head) + chains.Flatten() + tail
            let edits = new DeterministicLcg(371u).Generate<DocumentEdit>(stages.Count, (rng, index) => {
                (double dx, DeterministicLcg next) = rng.NextRange(-40d, 40d);
                (double dy, DeterministicLcg after) = next.NextRange(-20d, 20d);
                (int column, int row) = index switch {
                    0 => (0, Rows / 2),
                    var last when last == stages.Count - 1 => (Columns + 1, Rows / 2),
                    _ => (1 + (index - 1) % Columns, (index - 1) / Columns),
                };
                PointF pivot = new((float)(column * 160d + dx), (float)(row * 70d + dy));
                return (new DocumentEdit.Place(new ObjectSource.Instance(stages[index]), pivot), after);
            })
            from placed in DocumentEdit.Apply(document, new VerbNoun("Place", "Components"), toSeq(edits.Items))
            let links = chains.Map(chain => Link(head, chain[0], 0))
                + chains.Bind(static chain => chain.Zip(chain.Tail)).Map(static pair => Link(pair.First, pair.Second, 0))
                + chains.Zip(chains.Tail).Bind(static pair => pair.First.Zip(pair.Second.Tail)).Map(static pair => Link(pair.First, pair.Second, 1))
                + chains.Map(chain => Link(chain[^1], tail, 0))
            from wired in DocumentEdit.Apply(document, new VerbNoun("Wire", "Components"), links.Map(static DocumentEdit (link) =>
                new DocumentEdit.Wire(new WireEdit.Connect(link.Source.Parameters.Output(0), link.Target.Parameters.Input(link.Input)))).Strict())
            let objects = toSeq(document.Objects.Forwards).Strict()
            let initial = toHashMap(objects.Map(static item => (item.InstanceId, (item.Attributes.Pivot, item.Attributes.AggregateBounds))))
            let edges = links.Map(static link => (link.Source.InstanceId, link.Target.InstanceId)).Strict()
            let arrange = IO.lift(() => ObjectPlacement.Arranged(document, objects, placements, SnappingSettings.Default)).OnMainThread
            from baseline in arrange
            select new PlacementCase(arrange, Validated(initial, edges, baseline)),
            cancellationToken: Cancellation);
    }

    [Benchmark]
    public Seq<(IDocumentObject Object, PointF Pivot)> Arranged()
        => _moves = DigestValidator.Required(_scope).Run(DigestValidator.Required(_case).Arrange);

    [GlobalCleanup]
    public void Verify()
        => RhinoBenchHost.CloseSession(ref _scope, IO.lift(() => {
            HashMap<Guid, PointF> expected = DigestValidator.Required(_case).Expected;
            HashMap<Guid, PointF> actual = Pivots(_moves);
            DigestValidator.Require("Measured placement retained the validated object-to-pivot correspondence",
                _moves.Count == expected.Count && actual == expected);
        }).OnMainThread);

    private static (Component Source, Component Target, int Input) Link(Component source, Component target, int input) => (source, target, input);

    private static HashMap<Guid, PointF> Pivots(Seq<(IDocumentObject Object, PointF Pivot)> moves)
        => toHashMap(moves.Map(static move => (move.Object.InstanceId, move.Pivot)));

    private HashMap<Guid, PointF> Validated(HashMap<Guid, (PointF Pivot, RectangleF Bounds)> initial,
        Seq<(Guid Source, Guid Target)> edges, Seq<(IDocumentObject Object, PointF Pivot)> moves) {
        HashMap<Guid, PointF> moved = Pivots(moves);
        DigestValidator.Require("Placement moved distinct fixture objects to finite pivots", !moves.IsEmpty && moves.Count == moved.Count
            && moved.ForAll((id, pivot) => initial.ContainsKey(id) && float.IsFinite(pivot.X) && float.IsFinite(pivot.Y)));
        HashMap<Guid, RectangleF> placed = initial.Map((id, start) => start.Bounds + moved.Find(id).Map(pivot => pivot - start.Pivot).IfNone(PointF.Empty));
        RectangleF[] boxes = [.. placed.Values.OrderBy(static box => box.Left)];
        DigestValidator.Require("Layered placement ordered every wire left to right", Layout is not PlacementRegime.Layered
            || edges.ForAll(edge => placed[edge.Source].Right < placed[edge.Target].Left));
        DigestValidator.Require("Placement separated all fixture bounds", boxes.Index().All(entry => boxes.Skip(entry.Index + 1)
            .TakeWhile(other => other.Left < entry.Item.Right)
            .All(other => other.Right <= entry.Item.Left || entry.Item.Bottom <= other.Top || other.Bottom <= entry.Item.Top)));
        return moved;
    }
}
