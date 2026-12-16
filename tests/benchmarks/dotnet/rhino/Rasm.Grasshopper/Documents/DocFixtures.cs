using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Undo;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Benchmarks.Documents;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Ladder(Document Document, ModularHost<AffineStage> Head, Seq<Seq<ModularHost<AffineStage>>> Chains, ModularHost<SumStage> Tail) {
    public Seq<Guid> Objects => [Head.InstanceId, .. Chains.Bind(static chain => chain.Map(static stage => stage.InstanceId)), Tail.InstanceId];
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AffineStage : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(new(0x6f0d3a52, 0x8c1b, 0x4f47, 0x9a, 0x5e, 0x2b, 0x7c, 0x41, 0xd8, 0xe9, 0x03), static (double value, double bias) => value * 1.01d + bias);
}

public sealed class SumStage : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(new(0xb2e64c19, 0x3d7a, 0x4e05, 0x8f, 0x61, 0x9c, 0x0a, 0x57, 0xd2, 0xe4, 0xb8), static (Tree<double> values) => values.AllItems.Sum());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DocFixtures {
    internal const int Width = 10;

    internal static int Depth(int components) => (components - 2) / Width;

    internal static int Wires(int components) => 2 * Width + 1 + (2 * Width - 1) * (Depth(components) - 1);

    internal static IO<Ladder> Built(int components)
        => (from document in IO.lift(static () => Document.NewInertDocument())
            let head = Staged<AffineStage>(new DeterministicLcg(371u), column: 0, row: Width / 2)
            let chains = toSeq(Range(0, Width)).Map(chain => toSeq(Range(0, Depth(components)))
                .Map(level => Staged<AffineStage>(new DeterministicLcg(372u + (uint)(chain * 1_000 + level)), level + 1, chain)).Strict()).Strict()
            let tail = Staged<SumStage>(new DeterministicLcg(373u), Depth(components) + 1, Width / 2)
            from placed in DocumentEdit.Apply(document, new VerbNoun("Place", "Ladder"), head.Edit.Cons(chains.Flatten().Map(static stage => stage.Edit)).Add(tail.Edit))
            from wired in DocumentEdit.Apply(document, new VerbNoun("Wire", "Ladder"), Wiring(head.Stage, chains.Map(static chain => chain.Map(static stage => stage.Stage)), tail.Stage).Map<DocumentEdit>(static connect => new DocumentEdit.Wire(connect)))
            select new Ladder(document, head.Stage, chains.Map(static chain => chain.Map(static stage => stage.Stage)), tail.Stage)).OnMainThread;

    private static (ModularHost<T> Stage, DocumentEdit Edit) Staged<T>(DeterministicLcg rng, int column, int row) where T : IDefined<ObjectDefinition> {
        (double dx, DeterministicLcg next) = rng.NextRange(-40d, 40d);
        (double dy, _) = next.NextRange(-20d, 20d);
        ModularHost<T> stage = new();
        return (stage, new DocumentEdit.Place(new ObjectSource.Instance(stage), new PointF((float)(column * 160d + dx), (float)(row * 70d + dy))));
    }

    private static Seq<WireEdit.Connect> Wiring(ModularHost<AffineStage> head, Seq<Seq<ModularHost<AffineStage>>> chains, ModularHost<SumStage> tail)
        => chains.Map(chain => Connected(head, chain[0], 0))
            + chains.Bind(static chain => chain.Zip(chain.Tail)).Map(static pair => Connected(pair.First, pair.Second, 0))
            + chains.Zip(chains.Tail).Bind(static pair => pair.First.Zip(pair.Second.Tail)).Map(static pair => Connected(pair.First, pair.Second, 1))
            + chains.Map(chain => Connected(chain[^1], tail, 0))
            + Connected(head, tail, 0);

    private static WireEdit.Connect Connected(Component source, Component target, int input) => new(source.Parameters.Output(0), target.Parameters.Input(input));
}
