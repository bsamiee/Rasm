using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using QuikGraph;
using Rasm.Benchmarks.Harness;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Doc;

namespace Rasm.Rhino.Benchmarks.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AffineStage : Component<AffineStage>, IComponentDefinition<AffineStage> {

    // --- [CONSTRUCTION]

    public AffineStage() { }

    public AffineStage(GrasshopperIO.IReader reader) : base(reader) { }

    // --- [DEFINITION]

    public static Nomen DeclaredNomen => new("AffineStage", "Scales and offsets an input value", "Maths", "Benchmarks");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<AffineStage> ports) {
        Func<IDataAccess, Fin<double>> value = ports.Item(new NumberParameter("Value", "X", "Input scalar", Access.Item));
        Func<IDataAccess, Fin<double>> bias = ports.Item(new NumberParameter("Bias", "B", "Additive offset", Access.Item));
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Result", "Y", "Scaled output", Access.Item));
        return access =>
            from x in value(access)
            from b in bias(access)
            select output(access, (x * 1.01d) + b);
    }

    public static Seq<double> ReadOutput(AffineStage component) =>
        toSeq(component.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None).AllItems).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Grasshopper")]
public class SolverAndPreviewBenchmarks : IDisposable {

    // --- [FIXTURES]

    private (Grasshopper2.Doc.Document Doc, AffineStage Head, AffineStage Tail)? _easy;
    private (Grasshopper2.Doc.Document Doc, AffineStage Head, AffineStage Tail)? _hard;
    private byte[] _storedEasy = [];
    private byte[] _storedHard = [];

    [GlobalSetup]
    public void PrepareGrasshopper() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _easy = RhinoBenchHost.Run(BuildParametricDag(stages: 15));
        _hard = RhinoBenchHost.Run(BuildParametricDag(stages: 120));
        _storedEasy = RhinoBenchHost.Run(DocumentFiles.Store(_easy.Value.Doc, FileContents.Objects));
        _storedHard = RhinoBenchHost.Run(DocumentFiles.Store(_hard.Value.Doc, FileContents.Objects));

        double easySolved = SolveParametricDag(hard: false);
        double hardSolved = SolveParametricDag(hard: true);
        DigestValidator.Require("Rhino.GH2.SolveSensitivity", hardSolved > easySolved * 2d);
        DigestValidator.Require("Rhino.GH2.WireGraph", AnalyzeWireGraphAndLayers(hard: true) > AnalyzeWireGraphAndLayers(hard: false));
        DigestValidator.Require("Rhino.GH2.Serialize", RoundTripIStorableDocument(hard: true) > RoundTripIStorableDocument(hard: false));
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _hard?.Doc.Close();
        _easy?.Doc.Close();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double SolveParametricDag(bool hard) {
        (Grasshopper2.Doc.Document doc, AffineStage head, AffineStage tail) = Optional(hard ? _hard : _easy).ToFin(Error.New("GH2 document not initialized.")).ThrowIfFail();
        head.Expire();
        Solution solution = RhinoBenchHost.Run(Solutions.Run(doc, SolutionMode.Headless));
        DigestValidator.Require("Rhino.GH2.SolutionCompleted", solution.Phase is SolutionPhase.Completed);
        Seq<double> outputs = AffineStage.ReadOutput(tail);
        DigestValidator.Require("Rhino.GH2.OutputCount", outputs.Count is 8);
        return outputs.Fold(0d, static (acc, val) => acc + val);
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int AnalyzeWireGraphAndLayers(bool hard) {
        (Grasshopper2.Doc.Document doc, _, _) = Optional(hard ? _hard : _easy).ToFin(Error.New("GH2 document not initialized.")).ThrowIfFail();
        WireGraph graph = WireGraph.Of(doc.Objects.Connectivity);
        Seq<Seq<Guid>> layers = graph.Layers();
        Seq<SEquatableEdge<Guid>> redundant = graph.Redundant();
        return layers.Count + graph.Graph.VertexCount + redundant.Count;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int RoundTripIStorableDocument(bool hard) {
        byte[] payload = hard ? _storedHard : _storedEasy;
        return RhinoBenchHost.Run((
            from restored in use(DocumentFiles.Read(payload), static held => IO.lift(held.Close))
            from reencoded in DocumentFiles.Store(restored, FileContents.Objects)
            select reencoded.Length).Bracket());
    }

    // --- [GENERATORS]

    private static IO<(Grasshopper2.Doc.Document Doc, AffineStage Head, AffineStage Tail)> BuildParametricDag(int stages) =>
        from doc in IO.lift(static () => Grasshopper2.Doc.Document.NewInertDocument())
        from created in toSeq(Enumerable.Range(0, stages)).TraverseM(_ => DocumentEdits.Add(doc, new AffineStage())).As()
        from seeded in IO.lift(() => {
            Seq<double> initialValues = toSeq(Enumerable.Range(1, 8).Select(static i => i * 0.5d)).Strict();
            created[0].Parameters.Input(0).PersistentDataWeak = Garden.ITreeFromList(initialValues);
            for (int index = 0; index < created.Count; index++)
                created[index].Parameters.Input(1).PersistentDataWeak = Garden.ITreeFromList(Seq(0.25d + (index * 0.01d)));
        })
        from wired in toSeq(Enumerable.Range(1, stages - 1)).TraverseM(index =>
            DocumentEdits.Connect(created[index - 1].Parameters.Output(0), created[index].Parameters.Input(0), ActionList.Empty)).As()
        select (doc, created[0], created[stages - 1]);
}
