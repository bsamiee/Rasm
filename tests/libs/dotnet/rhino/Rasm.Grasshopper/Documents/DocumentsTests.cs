using CsCheck;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DocumentsTests {
    [Fact]
    public async Task SolvingStaysDisabledUntilTheLastOverlappingPauseEnds() {
        bool enabled = SolutionServer.EnableSolutions;
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken token = TestContext.Current.CancellationToken;
        Task<Unit> second = await RhinoHost.RunAsync(Solutions.Paused([], IO.liftAsync(async () => {
            Task<Unit> pending = RhinoHost.RunAsync(Solutions.Paused([], IO.liftAsync(async () => {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                return unit;
            })));
            await Task.WhenAny(entered.Task, pending).WaitAsync(token);
            Assert.True(entered.Task.IsCompletedSuccessfully);
            return pending;
        })));
        try {
            (Fin<SolutionReport> refused, double difference) = await RhinoHost.RunAsync((
                from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]), Garden.TreeFromList([3d]))
                from blocked in Solutions.Solve(graph.Document, SolutionMode.Headless).Try().Run().As()
                from resumed in IO.liftAsync(() => {
                    release.SetResult();
                    return second.WaitAsync(token);
                })
                from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
                select (blocked, Assert.Single(Definition.Output<double>(graph.Component).AllItems))).Bracket());
            _ = Expect.FailedReason(refused, RhinoReason.Declined);
            Assert.Equal(8d, difference);
        } finally {
            _ = release.TrySetResult();
            try {
                await second;
            } finally {
                SolutionServer.EnableSolutions = enabled;
            }
        }
    }

    [Fact]
    public Task EvaluatingNamedInputsInReverseOrderMatchesAnIndependentlyWiredDefinition()
        => Gen.Int[1, 999].Select(Gen.Int[1, 999]).Array[1, 16].SampleAsync(static async pairs => {
            double[] differences = [.. pairs.Select(static pair => (double)pair.Item1)];
            Tree<double> costs = Garden.TreeFromList(pairs.Select(static pair => (double)pair.Item2));
            Tree<double> totals = Garden.TreeFromList(pairs.Select(static pair => (double)(pair.Item1 + pair.Item2)));
            (double[] direct, double[] named) = await RhinoHost.RunAsync((
                from native in Definition.With<Subtraction>()
                let gross = new Listen { UserName = "total", ClusterInput = true }
                let cost = new Listen { UserName = "cost", ClusterInput = true }
                let net = new Shout { UserName = "net", ClusterOutput = true }
                from assembled in IO.lift(() => {
                    Assert.True(native.Document.Objects.Add(gross));
                    Assert.True(native.Document.Objects.Add(cost));
                    Assert.True(native.Document.Objects.Add(net));
                    Assert.True(Connections.Connect(gross, native.Component.Parameters.Input(0), ActionList.Empty));
                    Assert.True(Connections.Connect(cost, native.Component.Parameters.Input(1), ActionList.Empty));
                    Assert.True(Connections.Connect(native.Component.Parameters.Output(0), net, ActionList.Empty));
                }).OnMainThread
                from graph in Definition.With<Subtraction>()
                let left = new Relay()
                let right = new Relay()
                let result = new Relay()
                from placed in DocumentEdit.Apply(graph.Document, ("Build", "Balance"),
                    new DocumentEdit.Place(new ObjectSource.Instance(right), new PointF(0, 140)),
                    new DocumentEdit.Place(new ObjectSource.Instance(left), PointF.Empty),
                    new DocumentEdit.Place(new ObjectSource.Instance(result), new PointF(400, 70)),
                    new DocumentEdit.Assign(left, totals),
                    new DocumentEdit.Assign(right, costs),
                    new DocumentEdit.Wire(new WireEdit.Connect(right, graph.Component.Parameters.Input(1))),
                    new DocumentEdit.Wire(new WireEdit.Connect(left, graph.Component.Parameters.Input(0))),
                    new DocumentEdit.Wire(new WireEdit.Connect(graph.Component.Parameters.Output(0), result)))
                from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
                from evaluated in Solutions.Evaluate(native.Document, Map<string, ITree>((cost.UserName, costs), (gross.UserName, totals)))
                select (result.State.Data.Tree().AllItems.Cast<double>().ToArray(),
                    evaluated.Outputs[net.UserName].AllItems.Cast<double>().ToArray())).Bracket());
            Assert.Equal(differences, direct);
            Assert.Equal(differences, named);
        });

    public static TheoryData<string, string, string, string, string, RhinoReason, string> AmbiguousPorts
        => new() {
            { "a", "a", "c", "d", "a", RhinoReason.Repeated, "a" },
            { "a", "b", "c", "c", "a", RhinoReason.Repeated, "c" },
            { "a", "b", "c", "d", "A", RhinoReason.Missing, "A" },
        };

    [Theory]
    [MemberData(nameof(AmbiguousPorts), DisableDiscoveryEnumeration = true)]
    public async Task EvaluationNamesTheAmbiguousOrUnknownPort(
        string first, string second, string left, string right, string input, RhinoReason reason, string offending) {
        Fin<SolutionReport> result = await RhinoHost.RunSafeAsync((
            from document in GrasshopperHost.Inert
            from placed in DocumentEdit.Apply(document, ("Place", "Ports"),
                new DocumentEdit.Place(new ObjectSource.Instance(new Listen { UserName = first, ClusterInput = true }), PointF.Empty),
                new DocumentEdit.Place(new ObjectSource.Instance(new Listen { UserName = second, ClusterInput = true }), new PointF(0, 100)),
                new DocumentEdit.Place(new ObjectSource.Instance(new Shout { UserName = left, ClusterOutput = true }), new PointF(300, 0)),
                new DocumentEdit.Place(new ObjectSource.Instance(new Shout { UserName = right, ClusterOutput = true }), new PointF(300, 100)))
            from evaluated in Solutions.Evaluate(document, Map<string, ITree>((input, Garden.TreeFromList(Seq(1d)))))
            select evaluated.Report).Bracket());
        Assert.Equal(offending, Expect.FailedReason(result, reason).Subject);
    }

    [Fact]
    public async Task ATruncatedDefinitionIsReportedAsUnreadable() {
        Fin<Document> failed = await RhinoHost.RunSafeAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]), Garden.TreeFromList([5d]))
            let archive = GrasshopperIO.DataBase.Node.Create(nameof(Document))
            from stored in IO.lift(() => graph.Document.Store(archive, FileContents.Objects))
            let bytes = GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null)
            from broken in use(() => new MemoryStream(bytes, 0, bytes.Length / 2, writable: false))
            from reopened in new GrasshopperSource.Content(broken).Open(new Opening())
            select reopened).Bracket());
        _ = Expect.FailedReason(failed, RhinoReason.Unreadable);
    }

    [Fact]
    public async Task UndoAndRedoRecomputeTheDownstreamStageAfterGrasshopperReopensTheArchive() {
        (double[] before, double[] after, double[] undo, double[] redo) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([5d, 9.5]), Garden.TreeFromList([2d, 0.25]))
            let downstream = Assert.IsType<Component>(Activator.CreateInstance(graph.Component.GetType()), exactMatch: false)
            from wired in DocumentEdit.Apply(graph.Document, ("Add", "Stage"),
                new DocumentEdit.Place(new ObjectSource.Instance(downstream), new PointF(300, 0)),
                new DocumentEdit.Assign(downstream.Parameters.Input(1), Garden.TreeFromList([1d, 8.25])),
                new DocumentEdit.Wire(new WireEdit.Connect(graph.Component.Parameters.Output(0), downstream.Parameters.Input(0))))
            from stream in use(static () => new MemoryStream())
            from stored in new GrasshopperTarget.Content(stream).Write(graph.Document, FileContents.Objects)
            from read in use(() => new Document(GrasshopperIO.IO.ReadNodeFromByteArray(stream.ToArray(), pathHint: null)), static held => IO.lift(held.Close))
            let upstream = Assert.IsType<Component>(read.Objects.Find(graph.Component.InstanceId), exactMatch: false)
            let output = Assert.IsType<Component>(read.Objects.Find(downstream.InstanceId), exactMatch: false)
            from solved in Solutions.Solve(read, SolutionMode.Headless)
            let original = Definition.Output<double>(output).AllItems.ToArray()
            from edited in DocumentEdit.Apply(read, ("Change", "Minuend"),
                new DocumentEdit.Assign(upstream.Parameters.Input(0), Garden.TreeFromList([7d, 13.5])))
            from solvedAgain in Solutions.Solve(read, SolutionMode.Headless)
            let changed = Definition.Output<double>(output).AllItems.ToArray()
            from undone in IO.lift(read.Undo.Undo).OnMainThread
            from restored in Solutions.Solve(read, SolutionMode.Headless)
            let previous = Definition.Output<double>(output).AllItems.ToArray()
            from redone in IO.lift(read.Undo.Redo).OnMainThread
            from replayed in Solutions.Solve(read, SolutionMode.Headless)
            select (original, changed, previous, Definition.Output<double>(output).AllItems.ToArray())).Bracket());
        Assert.Equal([2d, 1d], before);
        Assert.Equal([4d, 5d], after);
        Assert.Equal([2d, 1d], undo);
        Assert.Equal([4d, 5d], redo);
    }

    [Fact]
    public async Task CallerCancellationReachesTheRunningSolutionAndTheDocumentCanSolveAgain() {
        Atom<Seq<SolutionReport>> finished = Atom(Seq<SolutionReport>());
        (Fin<SolutionReport> canceled, bool hostCanceled, Seq<double> outputs) = await RhinoHost.RunAsync((
            from placed in Definition.With<Subtraction>(Garden.TreeFromList([5d, 9.5]), Garden.TreeFromList([2d, 0.25]))
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from watching in Solutions.Finished(placed.Document).Subscribe(report => ignore(finished.Swap(rows => rows.Add(report))))
            from stopped in IO.liftVAsync(async outer => {
                SolutionServer server = placed.Document.Solution;
                Atom<Option<Solution>> interrupted = Atom(Option<Solution>.None);
                void CancelRunning(object? sender, BeforeAfterEventArgs<Solution, SolutionPhase> args)
                    => _ = Optional(args.New).Filter(static phase => phase is SolutionPhase.Running).Iter(_ => source.Cancel());

                void Watch(object? sender, SolutionEventArgs args) {
                    _ = interrupted.Swap(_ => Some(args.Solution));
                    args.Solution.StateChanged += CancelRunning;
                }

                server.SolutionStarted += Watch;
                try {
                    using EnvIO environment = EnvIO.New(token: source.Token);
                    Fin<SolutionReport> result = await IO.liftVAsync(() => Solutions.Solve(placed.Document, SolutionMode.Headless).RunAsync(environment))
                        .Try().Run().As().RunAsync(outer);
                    return (result, HostCanceled: interrupted.Value.Exists(static solution => solution.Phase is SolutionPhase.Cancelled));
                } finally {
                    server.SolutionStarted -= Watch;
                    interrupted.Value.Iter(solution => solution.StateChanged -= CancelRunning);
                }
            })
            from recovered in Solutions.Solve(placed.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Collection(finished.Value,
                static item => Assert.Equal(SolutionPhase.Cancelled, item.Phase),
                item => Assert.Equal((recovered.Id, SolutionPhase.Completed), (item.Id, item.Phase))))
            select (stopped.result, stopped.HostCanceled, toSeq(Definition.Output<double>(placed.Component).AllItems).Strict())).Bracket());
        Assert.True(canceled.RequireFailure().Is(Errors.Cancelled));
        Assert.True(hostCanceled);
        Assert.Equal(Seq(3.0, 9.25), outputs);
    }

    [Fact]
    public async Task AnObjectAlreadyInAnotherDocumentCannotBeStolenByASecondPlacement() {
        (bool retained, bool absent, Fin<Applied> refused) = await RhinoHost.RunAsync((
            from owner in GrasshopperHost.Inert
            from other in GrasshopperHost.Inert
            let relay = new Relay()
            from placed in DocumentEdit.Apply(owner, ("Place", nameof(Relay)), new DocumentEdit.Place(new ObjectSource.Instance(relay), PointF.Empty))
            from failed in DocumentEdit.Apply(other, ("Transfer", nameof(Relay)),
                new DocumentEdit.Place(new ObjectSource.Instance(relay), PointF.Empty)).Try().Run().As()
            select (ReferenceEquals(relay, owner.Objects.Find(relay.InstanceId)), other.Objects.Find(relay.InstanceId) is null, failed)).Bracket());
        _ = Expect.FailedReason(refused, RhinoReason.Declined);
        Assert.True(retained);
        Assert.True(absent);
    }

    [Fact]
    public async Task SimultaneousEvaluationsDoNotShareInputsOrReplaceTheOriginalDefinition() {
        (double[] results, double original) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([53d]), Garden.TreeFromList([3d]))
            let inlet = new Listen { UserName = nameof(Listen), ClusterInput = true }
            let outlet = new Shout { UserName = nameof(Shout), ClusterOutput = true }
            from wired in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(inlet));
                Assert.True(graph.Document.Objects.Add(outlet));
                Assert.True(Connections.Connect(inlet, graph.Component.Parameters.Input(0), ActionList.Empty));
                Assert.True(Connections.Connect(graph.Component.Parameters.Output(0), outlet, ActionList.Empty));
            }).OnMainThread
            from both in IO.liftAsync(() => Fixtures.TogetherAsync(
                () => EvaluateAsync(graph.Document, 13d),
                () => EvaluateAsync(graph.Document, 71d)))
            from detached in IO.lift(() => Assert.True(Connections.Disconnect(inlet, graph.Component.Parameters.Input(0), ActionList.Empty))).OnMainThread
            from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
            select (both, Assert.Single(Definition.Output<double>(graph.Component).AllItems))).Bracket());
        Assert.Equal([10d, 68d], results);
        Assert.Equal(50d, original);

        static async Task<double> EvaluateAsync(Document document, double value) {
            (Map<string, ITree> outputs, SolutionReport report) = await RhinoHost.RunAsync(
                Solutions.Evaluate(document, Map<string, ITree>((nameof(Listen), Garden.TreeFromList(Seq(value))))));
            _ = report.Valid.ThrowIfFail();
            return Assert.IsType<double>(Assert.Single(outputs[nameof(Shout)].AllItems));
        }
    }
}
