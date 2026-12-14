using CsCheck;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Diagnostics;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Doc;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Rasm.Traversals;
using Xunit;

namespace Rasm.Grasshopper.Tests.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DocumentsTests(Fixtures fixtures) {

    // --- [PROGRAMS]

    [Fact]
    public async Task EvaluateRoutesEveryInputValueThroughTheDefinitionOnEachRun() {
        Document document = await fixtures.TakeAsync(Relayed(Seq("x")));
        await s_values.SampleAsync(async values => Assert.Equal(values, await RhinoHost.RunAsync(Evaluated(document, "x", values))));
    }

    [Fact]
    public async Task EvaluateOfAnInputTheDefinitionLacksFailsAsMissing() {
        Document document = await fixtures.TakeAsync(Relayed(Seq("x")));
        Fault<RhinoReason> fault = (await Evaluated(document, "z", Seq(1.0)).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Missing, (object?)"z"), (fault.Reason, fault.Subject));
    }

    [Fact]
    public async Task EvaluateOfTwoInputsOfOneNameFailsAsRepeated() {
        Document document = await fixtures.TakeAsync(Relayed(Seq("x", "x")));
        Fault<RhinoReason> fault = (await Evaluated(document, "x", Seq(1.0)).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Repeated, "x"), (fault.Reason, fault.Subject as string));
    }

    // --- [FILES]

    [Fact]
    public async Task StoredComponentDocumentPreservesInputsAndWiresForASecondSolution() {
        (Seq<double> first, Seq<double> second) = await RhinoHost.RunAsync((
            from placed in Subtraction.Placed([5.0, 9.5], [2.0, 0.25])
            from downstream in DocumentEdits.Add(placed.Document, new Subtraction())
            from fed in IO.lift(() => { downstream.Parameters.Input(1).PersistentDataWeak = Garden.ITreeFromList(Seq(1.0, 8.25)); })
            from wired in DocumentEdits.Connect(placed.Component.Parameters.Output(0), downstream.Parameters.Input(0), ActionList.Empty)
            from bytes in DocumentFiles.Store(placed.Document, FileContents.Objects)
            from read in use(DocumentFiles.Read(bytes), static held => IO.lift(held.Close))
            let restored = Assert.IsType<Subtraction>(read.Objects.Find(placed.Component.InstanceId))
            let output = Assert.IsType<Subtraction>(read.Objects.Find(downstream.InstanceId))
            from solved in Solutions.Run(read, SolutionMode.Headless)
            let original = Subtraction.Solved(output)
            from edited in IO.lift(() => {
                IParameter input = restored.Parameters.Input(0);
                input.PersistentDataWeak = Garden.ITreeFromList(Seq(7.0, 11.5));
                input.Expire();
            })
            from solvedAgain in Solutions.Run(read, SolutionMode.Headless)
            select (original, Subtraction.Solved(output))).Bracket());
        Assert.Equal(Seq(2.0, 1.0), first);
        Assert.Equal(Seq(4.0, 3.0), second);
    }

    // --- [SOLUTIONS]

    [Fact]
    public async Task CallerCancellationReachesTheRunningSolutionAndTheDocumentCanSolveAgain() {
        (Fin<Solution> canceled, bool hostCanceled, Seq<double> outputs) = await RhinoHost.RunAsync((
            from placed in Subtraction.Placed([5.0, 9.5], [2.0, 0.25])
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from stopped in IO.liftVAsync(async () => {
                SolutionServer server = placed.Document.Solution;
                Atom<Option<Solution>> interrupted = Atom(Option<Solution>.None);
                void CancelRunning(object? sender, BeforeAfterEventArgs<Solution, SolutionPhase> args) {
                    if (args.New is SolutionPhase.Running)
                        source.Cancel();
                }

                void Watch(object? sender, SolutionEventArgs args) {
                    _ = interrupted.Swap(_ => Some(args.Solution));
                    args.Solution.StateChanged += CancelRunning;
                }

                server.SolutionStarted += Watch;
                try {
                    Fin<Solution> result = await Session.RunSafeAsync(Solutions.Run(placed.Document, SolutionMode.Headless), source.Token);
                    return (result, HostCanceled: interrupted.Value.Exists(static solution => solution.Phase is SolutionPhase.Cancelled));
                } finally {
                    server.SolutionStarted -= Watch;
                    interrupted.Value.Iter(solution => solution.StateChanged -= CancelRunning);
                }
            })
            from recovered in Solutions.Run(placed.Document, SolutionMode.Headless)
            select (stopped.result, stopped.HostCanceled, Subtraction.Solved(placed.Component))).Bracket());
        Assert.True(canceled.RequireFailure().Single<Error>().Is(Errors.Cancelled));
        Assert.True(hostCanceled);
        Assert.Equal(Seq(3.0, 9.25), outputs);
    }

    // --- [EDITS]

    [Fact]
    public async Task AddingAnObjectAnyDocumentHoldsFailsAsDeclinedWithTheHostCauseAndLeavesItWithItsOwner() {
        Document owner = await fixtures.TakeAsync(Inert);
        Document other = await fixtures.TakeAsync(Inert);
        Relay relay = await RhinoHost.RunAsync(DocumentEdits.Add(owner, new Relay()));
        Fault<RhinoReason>[] faults = [(await DocumentEdits.Add(owner, relay).RequireFailureAsync()).Single<Fault<RhinoReason>>(), (await DocumentEdits.Add(other, relay).RequireFailureAsync()).Single<Fault<RhinoReason>>()];
        Assert.All(faults, static fault => Assert.Equal((RhinoReason.Declined, true), (fault.Reason, fault.Inner.Exists(static inner => inner.HasException<LoggedException>()))));
        Assert.Equal((true, false), await RhinoHost.RunAsync(IO.lift(() => (owner.Objects.Find(relay.InstanceId) is not null, other.Objects.Find(relay.InstanceId) is not null))));
    }

    // --- [GENERATORS]

    private static readonly Gen<Seq<double>> s_values = Gen.Int[-1_000_000, 1_000_000].Array[1, 12].Select(static steps => toSeq(steps).Map(static step => step * ModelGrid.Model.Absolute).Strict());

    // --- [INPUTS]

    private static IO<Fixture<Document>> Inert { get; } =
        IO.lift(static () => Document.NewInertDocument()).Map(static document => new Fixture<Document>(document, _ => IO.lift(document.Close)));

    private static IO<Fixture<Document>> Relayed(Seq<string> inputs)
        => from document in IO.lift(static () => Document.NewInertDocument())
           from shout in DocumentEdits.Add(document, new Shout { UserName = "y", ClusterOutput = true })
           from listens in inputs.MapM(name => DocumentEdits.Add(document, new Listen { UserName = name, ClusterInput = true }).Bind(listen => DocumentEdits.Connect(listen, shout, ActionList.Empty)))
           select new Fixture<Document>(document, _ => IO.lift(document.Close));

    private static IO<Seq<double>> Evaluated(Document document, string input, Seq<double> values)
        => DocumentFiles.Evaluate(document, Map((input, Garden.ITreeFromList(values))))
            .Map(static outputs => toSeq(outputs["y"].TryConvert<double>(CancellationToken.None).AllItems).Strict());
}
