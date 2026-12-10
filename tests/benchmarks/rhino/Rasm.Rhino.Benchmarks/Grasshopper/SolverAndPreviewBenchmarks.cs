using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.UI;
using Grasshopper2.Undo;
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
}

public sealed class SumStage : Component<SumStage>, IComponentDefinition<SumStage> {

    // --- [CONSTRUCTION]

    public SumStage() { }

    public SumStage(GrasshopperIO.IReader reader) : base(reader) { }

    // --- [DEFINITION]

    public static Nomen DeclaredNomen => new("SumStage", "Reduces all branches of a tree", "Maths", "Benchmarks");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<SumStage> ports) {
        Func<IDataAccess, Fin<Tree<double>>> values = ports.Tree(new NumberParameter("Values", "X", "Input tree", Access.Tree));
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Sum", "S", "Sum of values", Access.Item));
        return access => values(access).Map(tree => output(access, tree.AllItems.Sum()));
    }
}

public sealed class CancellationStage : Component<CancellationStage>, IComponentDefinition<CancellationStage> {

    // --- [CONSTRUCTION]

    public CancellationStage() { }

    public CancellationStage(GrasshopperIO.IReader reader) : base(reader) { }

    // --- [CANCELLATION]

    private Action<Solution>? _request;

    internal void Arm(Action<Solution> cancel) => _request = cancel;

    // --- [DEFINITION]

    public static Nomen DeclaredNomen => new("CancellationStage", "Cancels a running diamond solution", "Maths", "Benchmarks");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<CancellationStage> ports) {
        Func<IDataAccess, Fin<double>> value = ports.Item(new NumberParameter("Value", "X", "Input scalar", Access.Item));
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Result", "Y", "Output scalar", Access.Item));
        return access => value(access).Map(x => {
            Interlocked.Exchange(ref ports.Owner._request, value: null)?.Invoke(access.Solution);
            return output(access, x);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Grasshopper")]
public class SolverAndPreviewBenchmarks {

    // --- [FIXTURES]

    private const int ValueCount = 64;
    private const double HeadBias = 0.25d;
    private static readonly TimeProvider s_clock = TimeProvider.System;

    private (Grasshopper2.Doc.Document Doc, SumStage Tail, Option<CancellationStage> Probe) _serial;
    private (Grasshopper2.Doc.Document Doc, SumStage Tail, Option<CancellationStage> Probe) _parallel;
    private (Grasshopper2.Doc.Document Doc, SumStage Tail, Option<CancellationStage> Probe) _cancellable;
    private byte[] _stored = [];
    private long _cancelledAt;
    private double _worstCancellationMilliseconds;
    private bool _cancellationFailed;
    private bool _solversPrepared;
    private bool _cancellationPrepared;

    [Params(50, 1_000)]
    public int Components { get; init; }

    [GlobalSetup(Targets = [nameof(SolveSingleThreaded), nameof(SolveMultiThreaded), nameof(AnalyzeWireGraphAndLayers), nameof(RoundTripIStorableDocument)])]
    public void PrepareGrasshopper() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _serial = RhinoBenchHost.Run(BuildParametricDag(Components, ThreadingState.SingleThreaded, None));
        _parallel = RhinoBenchHost.Run(BuildParametricDag(Components, ThreadingState.MultiThreaded, None));
        _stored = RhinoBenchHost.Run(DocumentFiles.Store(_parallel.Doc, FileContents.Objects));

        DigestValidator.Require("Rhino.GH2.SingleThreadedComponents", SolveSingleThreaded() >= Components);
        DigestValidator.Require("Rhino.GH2.MultiThreadedComponents", SolveMultiThreaded() >= Components);
        VerifySolved(_serial.Tail);
        VerifySolved(_parallel.Tail);
        VerifyGraph(_parallel.Doc);
        _ = RhinoBenchHost.Run((
            from restored in use(DocumentFiles.Read(_stored), static held => IO.lift(held.Close))
            from verified in IO.lift(() => VerifyGraph(restored))
            select unit).Bracket());
        DigestValidator.Require("Rhino.GH2.Serialize", RoundTripIStorableDocument() > 0);
        _solversPrepared = true;
    }

    [GlobalSetup(Target = nameof(CancelMidSolve))]
    public void PrepareCancellation() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _cancellable = RhinoBenchHost.Run(BuildParametricDag(Components, ThreadingState.MultiThreaded, Some(new CancellationStage())));
        CancelMidSolve();
        VerifyCancellation();
        _worstCancellationMilliseconds = 0d;
        _cancellationPrepared = true;
    }

    [GlobalCleanup(Targets = [nameof(SolveSingleThreaded), nameof(SolveMultiThreaded), nameof(AnalyzeWireGraphAndLayers), nameof(RoundTripIStorableDocument)])]
    public void CloseGrasshopper() {
        try {
            if (_solversPrepared) {
                VerifySolved(_serial.Tail);
                VerifySolved(_parallel.Tail);
            }
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => {
                _parallel.Doc?.Close();
                _serial.Doc?.Close();
            });
        }
    }

    [GlobalCleanup(Target = nameof(CancelMidSolve))]
    public void CloseCancellation() {
        try {
            if (_cancellationPrepared)
                VerifyCancellation();
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _cancellable.Doc?.Close());
        }
    }

    // --- [BENCHMARKS]

    [Benchmark]
    public int SolveSingleThreaded() => Solve(_serial.Doc);

    [Benchmark]
    public int SolveMultiThreaded() => Solve(_parallel.Doc);

    [Benchmark]
    public void CancelMidSolve() {
        _cancelledAt = 0;
        _cancellable.Probe.IfNone(static () => throw new InvalidOperationException("Cancellation probe missing.")).Arm(solution => {
            _cancelledAt = s_clock.GetTimestamp();
            solution.Cancel();
        });
        _cancellable.Doc.Objects.ExpireAll();
        using CancellationTokenSource source = new();
        Solution stopped = _cancellable.Doc.Solution.StartWait(source, SolutionMode.Headless);
        double elapsed = _cancelledAt is 0 ? double.PositiveInfinity : s_clock.GetElapsedTime(_cancelledAt).TotalMilliseconds;
        _cancellationFailed |= stopped.Phase is not SolutionPhase.Cancelled;
        _worstCancellationMilliseconds = double.Max(_worstCancellationMilliseconds, elapsed);
    }

    [Benchmark]
    public int AnalyzeWireGraphAndLayers() {
        WireGraph graph = WireGraph.Of(_parallel.Doc.Objects.Connectivity);
        return graph.Layers().Count + graph.Graph.VertexCount + graph.Redundant().Count;
    }

    [Benchmark]
    public int RoundTripIStorableDocument() => RhinoBenchHost.Run((
        from restored in use(DocumentFiles.Read(_stored), static held => IO.lift(held.Close))
        from reencoded in DocumentFiles.Store(restored, FileContents.Objects)
        select reencoded.Length).Bracket());

    // --- [ORACLES]

    private void VerifySolved(SumStage tail) {
        double expected = (from branch in Enumerable.Range(0, Components - 2)
                           from index in Enumerable.Range(1, ValueCount)
                           select (((index * 0.5d * 1.01d) + HeadBias) * 1.01d) + Bias(branch)).Sum();
        double actual = tail.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None).AllItems.Single();
        DigestValidator.Require("Rhino.GH2.DiamondSum", double.Abs(expected - actual) <= expected * 1e-10d);
    }

    private void VerifyGraph(Grasshopper2.Doc.Document document) {
        WireGraph graph = WireGraph.Of(document.Objects.Connectivity);
        Seq<Seq<Guid>> layers = graph.Layers();
        DigestValidator.Require("Rhino.GH2.DiamondVertices", graph.Graph.VertexCount == Components);
        DigestValidator.Require("Rhino.GH2.DiamondEdges", graph.Graph.EdgeCount == 2 * (Components - 2));
        DigestValidator.Require("Rhino.GH2.DiamondLayers", layers.Count is 3 && layers[0].Count is 1 && layers[1].Count == Components - 2 && layers[2].Count is 1);
    }

    private void VerifyCancellation() {
        DigestValidator.Require("Rhino.GH2.Cancelled", !_cancellationFailed);
        DigestValidator.RequireFiniteInRange("Rhino.GH2.CancelLatencyMs", _worstCancellationMilliseconds, 0d, 16d);
        Console.WriteLine(string.Create(CultureInfo.InvariantCulture, $"GH2 cancellation latency, maximum ms: {_worstCancellationMilliseconds:F3}"));
    }

    private static int Solve(Grasshopper2.Doc.Document doc) {
        doc.Objects.ExpireAll();
        return RhinoBenchHost.Run(Solutions.Run(doc, SolutionMode.Headless)).ComputableCount;
    }

    // --- [GENERATORS]

    private static double Bias(int branch) => 0.5d + (branch * 0.01d);

    private static IO<(Grasshopper2.Doc.Document Doc, SumStage Tail, Option<CancellationStage> Probe)> BuildParametricDag(
        int components, ThreadingState threading, Option<CancellationStage> probe) =>
        from doc in IO.lift(static () => Grasshopper2.Doc.Document.NewInertDocument())
        from head in DocumentEdits.Add(doc, new AffineStage { Threading = threading })
        from cancellation in probe.Traverse(held => DocumentEdits.Add(doc, held)).As()
        from branches in toSeq(Enumerable.Range(0, components - 2 - cancellation.Count())).TraverseM(_ => DocumentEdits.Add(doc, new AffineStage { Threading = threading })).As()
        from tail in DocumentEdits.Add(doc, new SumStage { Threading = threading })
        from seeded in IO.lift(() => {
            head.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList(Enumerable.Range(1, ValueCount).Select(static i => i * 0.5d));
            head.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList(Seq(HeadBias));
            branches.Iter(static (index, branch) => {
                branch.Parameters.Input(0).Modifiers = Modifiers.Empty.WithGrafting();
                branch.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList(Seq(Bias(index)));
            });
            tail.Parameters.Input(0).Modifiers = Modifiers.Empty.WithFlatten();
        })
        from wired in branches.TraverseM(branch => DocumentEdits.Connect(head.Parameters.Output(0), branch.Parameters.Input(0), ActionList.Empty)
            >> DocumentEdits.Connect(branch.Parameters.Output(0), tail.Parameters.Input(0), ActionList.Empty)).As()
        from interrupted in cancellation.Traverse(held => DocumentEdits.Connect(head.Parameters.Output(0), held.Parameters.Input(0), ActionList.Empty)
            >> DocumentEdits.Connect(held.Parameters.Output(0), tail.Parameters.Input(0), ActionList.Empty)).As()
        select (doc, tail, cancellation);
}
