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
    private const int Rows = 10;
    private EnvIO? _scope;
    private IO<Seq<(IDocumentObject Object, PointF Pivot)>>? _arrange;
    private HashMap<Guid, PointF> _initialPivots;
    private Seq<(Guid Source, Guid Target)> _edges;
    private ulong _expected;

    [Params(3, 10, 32, 100)]
    public int Columns { get; init; }

    [ParamsAllValues]
    public PlacementRegime Layout { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        Seq<ObjectPlacement> placements = Layout switch {
            PlacementRegime.Tidy => [new ObjectPlacement.Tidy()],
            PlacementRegime.Layered => [new ObjectPlacement.Layered()],
        };
        ((_arrange, _initialPivots, _edges), _scope) = RhinoBenchHost.OpenSession(
            from document in GrasshopperHost.Inert
            let head = new ModularHost<AffineStage>()
            let tail = new ModularHost<SumStage>()
            let chains = toSeq(Range(0, Rows)).Map(_ => toSeq(Range(0, Columns)).Map(static _ => new ModularHost<AffineStage>()).Strict()).Strict()
            let stages = Seq<Component>(head) + chains.Flatten().Map(static Component (stage) => stage) + tail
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
            let initialPivots = toHashMap(objects.Map(static item => (item.InstanceId, item.Attributes.Pivot)))
            let edges = links.Map(static link => (link.Source.InstanceId, link.Target.InstanceId)).Strict()
            select (IO.lift(() => ObjectPlacement.Arranged(document, objects, placements, SnappingSettings.Default)).OnMainThread, initialPivots, edges));
        try {
            _expected = Digest();
        } catch {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
            throw;
        }
    }

    [Benchmark]
    public Seq<(IDocumentObject Object, PointF Pivot)> Arranged() => RhinoBenchHost.Run(DigestValidator.Required(_arrange));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Arranged), _expected, Digest());
        } finally {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
        }
    }

    private static (Component Source, Component Target, int Input) Link(Component source, Component target, int input) => (source, target, input);

    private ulong Digest() {
        Seq<(IDocumentObject Object, PointF Pivot)> moves = Arranged();
        HashMap<Guid, PointF> finalPivots = moves.Fold(_initialPivots, static (held, move) => held.AddOrUpdate(move.Object.InstanceId, move.Pivot));
        bool ordered = Layout is not PlacementRegime.Layered
            || _edges.ForAll(edge => finalPivots.Find(edge.Source).Exists(source => finalPivots.Find(edge.Target).Exists(target => source.X < target.X)));
        DigestValidator.Require(nameof(Arranged), !moves.IsEmpty && moves.Count <= Rows * Columns + 2 && ordered
            && moves.ForAll(static move => float.IsFinite(move.Pivot.X) && float.IsFinite(move.Pivot.Y)));
        return DigestValidator.RequireNonZeroDigest(nameof(Arranged), DigestValidator.HashSpan([.. moves.Map(static move => move.Pivot)]));
    }
}
