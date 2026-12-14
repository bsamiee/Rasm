using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Doc;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Benchmarks.Doc;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Ladder(Document Document, AffineStage Head, Seq<Seq<AffineStage>> Chains, SumStage Tail) {
    public Seq<Guid> Objects => [Head.InstanceId, .. Chains.Bind(static chain => chain.Map(static stage => stage.InstanceId)), Tail.InstanceId];
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AffineStage : DefinedComponent {
    public AffineStage() : base(new Nomen("AffineStage", "Scales an input value and adds a bias", "Maths", "Benchmarks")) { }

    public AffineStage(GrasshopperIO.IReader reader) : base(reader) { }

    protected override Func<IDataAccess, Fin<Unit>> Define(Ports ports) {
        Func<IDataAccess, Fin<double>> value = ports.Input(Port.Item(new NumberParameter("Value", "X", "Input scalar")));
        Func<IDataAccess, Fin<double>> bias = ports.Input(Port.Item(new NumberParameter("Bias", "B", "Additive offset")));
        Func<IDataAccess, double, Unit> output = ports.Output(Port.Item(new NumberParameter("Result", "Y", "Scaled output")));
        return access =>
            from x in value(access)
            from b in bias(access)
            select output(access, (x * 1.01d) + b);
    }
}

public sealed class SumStage : DefinedComponent {
    public SumStage() : base(new Nomen("SumStage", "Reduces every branch of a tree", "Maths", "Benchmarks")) { }

    public SumStage(GrasshopperIO.IReader reader) : base(reader) { }

    protected override Func<IDataAccess, Fin<Unit>> Define(Ports ports) {
        Func<IDataAccess, Fin<Tree<double>>> values = ports.Input(Port.Tree(new NumberParameter("Values", "X", "Input tree")));
        Func<IDataAccess, double, Unit> output = ports.Output(Port.Item(new NumberParameter("Sum", "S", "Sum of values")));
        return access => values(access).Map(tree => output(access, tree.AllItems.Sum()));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DocFixtures {
    internal const int Width = 10;

    internal static int Depth(int components) => (components - 2) / Width;

    internal static int Wires(int components) => (2 * Width) + 1 + (((2 * Width) - 1) * (Depth(components) - 1));

    internal static IO<Ladder> Built(int components)
        => (from document in IO.lift(static () => Document.NewInertDocument())
            from head in Placed(document, new AffineStage(), new DeterministicLcg(371u), column: 0, row: Width / 2)
            from chains in toSeq(Range(0, Width)).TraverseM(chain => toSeq(Range(0, Depth(components)))
                .TraverseM(level => Placed(document, new AffineStage(), new DeterministicLcg(372u + (uint)((chain * 1_000) + level)), level + 1, chain)).As()).As()
            from tail in Placed(document, new SumStage(), new DeterministicLcg(373u), Depth(components) + 1, Width / 2)
            from wired in Wired(head, chains, tail)
            select new Ladder(document, head, chains, tail)).OnUiThread();

    private static IO<T> Placed<T>(Document document, T stage, DeterministicLcg rng, int column, int row) where T : IDocumentObject
        => from added in DocumentEdits.Add(document, stage)
           from moved in IO.lift(() => {
               (double dx, DeterministicLcg next) = rng.NextRange(-40d, 40d);
               (double dy, _) = next.NextRange(-20d, 20d);
               added.Attributes.Pivot = new PointF((float)((column * 160d) + dx), (float)((row * 70d) + dy));
           })
           select added;

    private static IO<Unit> Wired(AffineStage head, Seq<Seq<AffineStage>> chains, SumStage tail)
        => from fed in chains.TraverseM(chain => Connected(head.Parameters.Output(0), chain[0].Parameters.Input(0))).As()
           from carried in chains.Bind(static chain => chain.Zip(chain.Tail)).TraverseM(static pair => Connected(pair.First.Parameters.Output(0), pair.Second.Parameters.Input(0))).As()
           from crossed in chains.Zip(chains.Tail).Bind(static pair => pair.First.Zip(pair.Second.Tail))
               .TraverseM(static pair => Connected(pair.First.Parameters.Output(0), pair.Second.Parameters.Input(1))).As()
           from gathered in chains.TraverseM(chain => Connected(chain[^1].Parameters.Output(0), tail.Parameters.Input(0))).As()
           from shortcut in Connected(head.Parameters.Output(0), tail.Parameters.Input(0))
           select unit;

    private static IO<Unit> Connected(IParameter source, IParameter target) => DocumentEdits.Connect(source, target, ActionList.Empty);
}
