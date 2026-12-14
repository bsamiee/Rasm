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

    public double Sum => Tail.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None).AllItems.Single();
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AffineStage : Component<AffineStage>, IComponentDefinition<AffineStage> {
    internal const double Gain = 1.01d;

    public AffineStage() { }

    public AffineStage(GrasshopperIO.IReader reader) : base(reader) { }

    public static Nomen DeclaredNomen => new("AffineStage", "Scales an input value and adds a bias", "Maths", "Benchmarks");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<AffineStage> ports) {
        Func<IDataAccess, Fin<double>> value = ports.Item(new NumberParameter("Value", "X", "Input scalar", Access.Item));
        Func<IDataAccess, Fin<double>> bias = ports.Item(new NumberParameter("Bias", "B", "Additive offset", Access.Item));
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Result", "Y", "Scaled output", Access.Item));
        return access =>
            from x in value(access)
            from b in bias(access)
            select output(access, (x * Gain) + b);
    }
}

public sealed class SumStage : Component<SumStage>, IComponentDefinition<SumStage> {
    public SumStage() { }

    public SumStage(GrasshopperIO.IReader reader) : base(reader) { }

    public static Nomen DeclaredNomen => new("SumStage", "Reduces every branch of a tree", "Maths", "Benchmarks");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<SumStage> ports) {
        Func<IDataAccess, Fin<Tree<double>>> values = ports.Tree(new NumberParameter("Values", "X", "Input tree", Access.Tree));
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Sum", "S", "Sum of values", Access.Item));
        return access => values(access).Map(tree => output(access, tree.AllItems.Sum()));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DocFixtures {
    internal const int Width = 10;
    private const int Values = 64;
    private const double HeadBias = 0.25d;

    internal static int Depth(int components) => (components - 2) / Width;

    internal static int Wires(int components) => (2 * Width) + 1 + (((2 * Width) - 1) * (Depth(components) - 1));

    internal static IO<Ladder> Built(int components)
        => (from document in IO.lift(static () => Document.NewInertDocument())
            from head in Placed(document, new AffineStage(), new DeterministicLcg(371u), column: 0, row: Width / 2)
            from chains in toSeq(Range(0, Width)).TraverseM(chain => toSeq(Range(0, Depth(components)))
                .TraverseM(level => Placed(document, new AffineStage(), new DeterministicLcg(372u + (uint)((chain * 1_000) + level)), level + 1, chain)).As()).As()
            from tail in Placed(document, new SumStage(), new DeterministicLcg(373u), Depth(components) + 1, Width / 2)
            from seeded in IO.lift(() => {
                head.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList(toSeq(Range(1, Values)).Map(static index => index * 0.5d));
                head.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList(Seq(HeadBias));
                chains.AsIterable().Iter(static (chain, index) => chain[0].Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList(Seq(Bias(index))));
                chains[0].Tail.AsIterable().Iter(static (stage, index) => stage.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList(Seq(Bias(index + 1))));
            })
            from wired in Wired(head, chains, tail)
            select new Ladder(document, head, chains, tail)).OnUiThread();

    internal static double Expected(int components) {
        Seq<double> head = toSeq(Range(1, Values)).Map(static index => (index * 0.5d * AffineStage.Gain) + HeadBias).Strict();
        Seq<Seq<double>> first = toSeq(Range(0, Width)).Map(chain => head.Map(value => (value * AffineStage.Gain) + Bias(chain)).Strict()).Strict();
        Seq<Seq<double>> last = toSeq(Range(1, Depth(components) - 1)).Fold(first, static (previous, level) =>
            previous.Map((values, chain) => (chain switch {
                0 => values.Map(value => (value * AffineStage.Gain) + Bias(level)),
                _ => values.Zip(previous[chain - 1], static (value, left) => (value * AffineStage.Gain) + left),
            }).Strict()).Strict());
        return Enumerable.Sum(head) + Enumerable.Sum(last.Bind(static chain => chain));
    }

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

    private static double Bias(int index) => 0.5d + (index * 0.01d);
}
