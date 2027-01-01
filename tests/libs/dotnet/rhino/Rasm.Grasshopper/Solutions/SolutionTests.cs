using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Xunit;

namespace Rasm.Grasshopper.Tests.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SolutionTests {

    // --- [SOLVING]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task SolvingStaysDisabledUntilTheLastOverlappingPauseEnds()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]), Garden.TreeFromList([3d]))
            from endFirst in Paused
            from endSecond in Paused
            from overlapped in endFirst
            from refused in graph.Document.Solve(SolutionMode.Headless).Try().Run().As()
            from resumed in endSecond
            from differences in Definition.Solved<double>(graph)
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Declined);
                Assert.Equal([8d], differences);
            })
            select unit).Bracket());

    private static IO<IO<Unit>> Paused
        => from entered in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
           from release in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
           from pause in Scopes.Forked(DocumentSolutions.Paused([], IO.liftAsync(environment => {
               entered.SetResult();
               return release.Task.WaitAsync(environment.Token).ToUnit();
           })))
           from begun in IO.liftAsync(environment => entered.Task.WaitAsync(environment.Token).ToUnit())
           select IO.lift(release.SetResult) >> pause.Await;

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task CallerCancellationReachesTheRunningSolutionAndTheDocumentCanSolveAgain()
        => RhinoHost.RunAsync((
            from placed in Definition.With<Subtraction>(Garden.TreeFromList([13d, 7.5]), Garden.TreeFromList([2d, 0.25]))
            from initial in placed.Document.Solve(SolutionMode.Headless)
            from valid in IO.lift(initial.Valid())
            from edited in placed.Document.Edit(("Change", "Minuend"), DocumentEdit.SetData(placed.Component.Parameters.Input(0), Garden.TreeFromList([5d, 9.5])))
            let server = placed.Document.Solution
            let finished = Atom(Seq<SolutionReport>())
            from watching in placed.Document.Finished().Subscribe(report => ignore(finished.Swap(rows => rows.Add(report))))
            from stopped in (
                from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
                let interrupted = Atom(Option<Solution>.None)
                let cancel = new EventHandler<BeforeAfterEventArgs<Solution, SolutionPhase>>((_, args)
                    => when(args.New is SolutionPhase.Running, IO.lift(source.Cancel)).As().Run())
                from released in Scopes.Released(() => interrupted.Value.Iter(solution => solution.StateChanged -= cancel))
                from started in HostEvent.Of<SolutionEventArgs>(handler => server.SolutionStarted += handler, handler => server.SolutionStarted -= handler)
                    .Subscribe(args => interrupted.Swap(_ => Some(args.Solution)).Iter(solution => solution.StateChanged += cancel))
                from result in IO.liftVAsync(() => placed.Document.Solve(SolutionMode.Headless).RunAsync(source.Token)).Try().Run().As()
                select (Result: result, Host: Assert.Single(interrupted.Value.ToSeq()))).Bracket()
            from retained in IO.lift(() => {
                Assert.Equal(initial.Id, placed.Component.Parameters.Output(0).State.CurrentId);
                Assert.Equal([11d, 7.25], Definition.Output<double>(placed.Component).AllItems);
            }).OnMainThread
            from recovered in placed.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.True(stopped.Result.RequireFailure().Is(Errors.Cancelled));
                Assert.Equal(SolutionPhase.Cancelled, stopped.Host.Phase);
                Assert.Equal(placed.Component.State.CurrentId, recovered.Id);
                Assert.Equal([(stopped.Host.Id, SolutionPhase.Cancelled), (placed.Component.State.CurrentId, SolutionPhase.Completed)],
                    finished.Value.Map(static report => (report.Id, report.Phase)));
                Assert.Equal([3d, 9.25], Definition.Output<double>(placed.Component).AllItems);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task UndoAndRedoRecomputeTheDownstreamStageAfterGrasshopperReopensTheArchive()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([5d, 9.5]), Garden.TreeFromList([2d, 0.25]))
            from downstream in IO.lift(Definition.Create<Subtraction, Component>).OnMainThread
            from wired in graph.Document.Edit(("Add", "Stage"),
                DocumentEdit.Place(downstream, new PointF(300, 0)),
                DocumentEdit.SetData(downstream.Parameters.Input(1), Garden.TreeFromList([1d, 8.25])),
                DocumentEdit.Connect(graph.Component.Parameters.Output(0), downstream.Parameters.Input(0)))
            from stream in use(static () => new MemoryStream())
            from stored in graph.Document.Write(stream, FileContents.Objects)
            from read in Scopes.Acquired(IO.lift(() => new Document(GrasshopperIO.IO.ReadNodeFromByteArray(stream.ToArray(), pathHint: null))).OnMainThread, DefinitionFiles.Close)
            from stages in IO.lift(() => (
                Upstream: Assert.IsType<Component>(read.Objects.Find(graph.Component.InstanceId), exactMatch: false),
                Downstream: Assert.IsType<Component>(read.Objects.Find(downstream.InstanceId), exactMatch: false))).OnMainThread
            from before in Definition.Solved<double>((read, stages.Downstream))
            from edited in read.Edit(("Change", "Minuend"), DocumentEdit.SetData(stages.Upstream.Parameters.Input(0), Garden.TreeFromList([7d, 13.5])))
            from results in Definition.Replayed<double>((read, stages.Downstream))
            from observed in IO.lift(() => Assert.Equal((Seq(2d, 1d), (Seq(4d, 5d), Seq(2d, 1d), Seq(4d, 5d))), (before, results)))
            select unit).Bracket());

    // --- [REPORTS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ACompletedSolutionKeepsEachRefusalWithTheComponentThatProducedIt()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([3d]), Garden.TreeFromList([41d]))
            let other = Definition.Create<Subtraction, Component>()
            from placed in graph.Document.Edit(("Measure", "Offcuts"),
                DocumentEdit.Place(other, new PointF(0, 200)),
                DocumentEdit.Rename(graph.Component, "Header"),
                DocumentEdit.Rename(other, "Sill"),
                DocumentEdit.SetData(other.Parameters.Input(0), Garden.TreeFromList([5d])),
                DocumentEdit.SetData(other.Parameters.Input(1), Garden.TreeFromList([73d])))
            from report in graph.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Fault<RhinoReason> refusal = Expect.FailedReason(report.Valid(), RhinoReason.Unfinished);
                Assert.Equal((graph.Component.State.CurrentId, SolutionPhase.Completed), refusal.Subject);
                Assert.Equal(new[] { graph.Component.InstanceId, other.InstanceId }.Order(), report.Messages
                    .Where(static row => row.Message.Level is MessageLevel.Error).Select(static row => row.Object.InstanceId).Order());
                Assert.Equal([("Header", $"41 {RhinoReason.Invalid.Message}"), ("Sill", $"73 {RhinoReason.Invalid.Message}")],
                    Assert.Single(refusal.Inner.ToSeq()).Failures<Fault<RhinoReason>>()
                        .Map(static leaf => Assert.IsType<(string Owner, string Reason)>(leaf.Subject))
                        .OrderBy(static leaf => leaf.Owner, StringComparer.Ordinal));
            })
            select unit).Bracket());

    [Fact]
    public Task ACancelledReadLeavesTheOriginalTypedTreeAvailableToTheNextReader()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            from output in IO.lift(() => {
                NumberParameter parameter = new() { PersistentData = Garden.TreeFromList([17d]) };
                Assert.True(document.Objects.Add(parameter));
                return parameter;
            }).OnMainThread
            from solved in document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Tree<double> published = Assert.IsType<Tree<double>>(output.State.Data.Tree(), exactMatch: false);
                Assert.True(output.Solved<double>(new CancellationToken(canceled: true)).RequireFailure().Is(Errors.Cancelled));
                Tree<double> read = output.Solved<double>(TestContext.Current.CancellationToken).ThrowIfFail();
                Assert.Same(published, read);
                Assert.Equal(17d, Assert.Single(read.NonNullItems));
            })
            select unit).Bracket());

    [Fact]
    public Task ReadingAnUntypedOutputRetainsItsSitesAndReportsEachIncompatibleValue()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let paths = Paths.CreateConsecutive(2, new Grasshopper2.Data.Path(7, 4), 1)
            let marker = new MetaData(("Gauge", 17))
            from output in IO.lift(() => {
                GenericParameter parameter = new() {
                    PersistentDataWeak = Garden.TreeFromTwigs(paths, [
                        Garden.TwigFromPears([Garden.Pear<object>(19d, marker), null, Garden.Pear<object>(7d)]),
                        Garden.TwigEmpty<object>(),
                    ]),
                };
                Assert.True(document.Objects.Add(parameter));
                return parameter;
            }).OnMainThread
            from solved in document.Solve(SolutionMode.Headless)
            from read in IO.lift(output.Solved<double>(TestContext.Current.CancellationToken))
            from observed in IO.lift(() => {
                Assert.Equal(paths, read.Paths);
                Assert.Equal([3, 0], read.AllTwigs.Select(static twig => twig.LeafCount));
                Assert.Equal([19d, 7d], read.NonNullItems);
                Assert.Equal((true, marker), (read.Twigs[0].NullAt(1), read.Twigs[0].MetaAt(0)));

                Seq<Fault<RhinoReason>> refusals = output.Solved<int>(TestContext.Current.CancellationToken).RequireFailure().Failures<Fault<RhinoReason>>();
                Assert.All(refusals, static refusal => Assert.Equal(Some(RhinoReason.Mismatched), refusal.Reason));
                Assert.Equal([
                    (output.InstanceId, new Site(paths[0], 0), typeof(double), typeof(int)),
                    (output.InstanceId, new Site(paths[0], 2), typeof(double), typeof(int)),
                ], refusals.Map(static refusal => Assert.IsType<(Guid Parameter, Site Site, Type Source, Type Target)>(refusal.Subject))
                    .OrderBy(static refusal => refusal.Site.Item));
            })
            select unit).Bracket());

    // --- [EVALUATION]

    [Fact]
    public Task ComparingSparseOutputsDistinguishesAnEmptyBranchFromANullSiteAndARevisedMark()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Paths paths = Paths.CreateConsecutive(2, new Grasshopper2.Data.Path(4, 7), 1);
            Tree<int> panels = Garden.TreeFromArrays(paths, [[11, 0, 23], []], nulls: [[false, true, false], []]);
            Tree<int> trimmed = Garden.TreeFromArrays(new Paths([paths[0]]), [[11, 0, 23]], nulls: [[false, true, false]]);
            OutputDifference shape = OutputDifference.Between(panels, trimmed);
            Assert.True(shape.Changed);
            Assert.Empty(shape.Sites);
            Tree<int> revised = Garden.TreeFromArrays(paths, [[11, 0, 23], []], [[MetaData.Empty, MetaData.Empty, new(("Mark", "B"))], []]);
            Assert.Equal([new Site(paths[0], 1), new Site(paths[0], 2)], OutputDifference.Between(panels, revised).Sites);
            Assert.False(OutputDifference.Between(revised, revised).Changed);
        }));

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ComparingARevisionWithANewInletReportsOnlyTheChangedOutputSite() {
        return RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeEmpty<double>(), Garden.TreeFromList([3d, 5d]))
            let gross = new Listen { UserName = "total", ClusterInput = true }
            let net = new Shout { UserName = "net", ClusterOutput = true }
            let cost = new Listen { UserName = "cost", ClusterInput = true }
            from published in graph.Document.Edit(("Publish", "Balance"),
                DocumentEdit.Place(gross, PointF.Empty),
                DocumentEdit.Place(net, new PointF(400, 70)),
                DocumentEdit.Connect(gross, graph.Component.Parameters.Input(0)),
                DocumentEdit.Connect(graph.Component.Parameters.Output(0), net))
            let values = Map<string, ITree>((gross.UserName, Garden.TreeFromList([53d, 71d])), (cost.UserName, Garden.TreeFromList([3d, 11d])))
            from changes in graph.Document.WithEvaluation(before =>
                graph.Document.Edit(("Expose", "Costs"),
                    DocumentEdit.Place(cost, new PointF(0, 140)),
                    DocumentEdit.Connect(cost, graph.Component.Parameters.Input(1)))
                .Bind(_ => graph.Document.WithEvaluation(after => Compare(before, after, values, cost.UserName, net.UserName))))
            from observed in IO.lift(() => {
                Assert.Empty(changes.Equal.Keys.ToSeq());
                Assert.Equal(net.UserName, Assert.Single(changes.Forward.Keys.ToSeq()));
                OutputDifference change = changes.Forward[net.UserName];
                ITree original = Assert.Single(change.Before.ToSeq());
                ITree revised = Assert.Single(change.After.ToSeq());
                Assert.Equal([50d, 66d], original.AllItems.Cast<double>());
                Assert.Equal([50d, 60d], revised.AllItems.Cast<double>());
                Assert.Equal(original.Paths, revised.Paths);
                Grasshopper2.Data.Path path = Assert.Single(original.Paths.Forwards);
                Assert.Equal(new Site(path, 1), Assert.Single(change.Sites));
                Assert.Equal(net.UserName, Assert.Single(changes.Reverse.Keys.ToSeq()));
                OutputDifference reverse = changes.Reverse[net.UserName];
                Assert.Equal([40d, 66d], Assert.Single(reverse.Before.ToSeq()).AllItems.Cast<double>());
                Assert.Equal([50d, 66d], Assert.Single(reverse.After.ToSeq()).AllItems.Cast<double>());
                Assert.Equal(new Site(path, 0), Assert.Single(reverse.Sites));
            })
            select unit).Bracket());

        static IO<(Map<string, OutputDifference> Forward, Map<string, OutputDifference> Reverse, Map<string, OutputDifference> Equal)> Compare(
            DocumentEvaluation before, DocumentEvaluation after, Map<string, ITree> values, string cost, string net)
            => from missing in before.Compare(after, values.Remove(cost)).Try().Run().As()
               from unknown in before.Compare(after, values.Add(net, Garden.TreeFromList([1d]))).Try().Run().As()
               from checkedNames in IO.lift(() => {
                   Assert.Equal(cost, Expect.FailedReason(missing, RhinoReason.Missing).Subject);
                   Assert.Equal(net, Expect.FailedReason(unknown, RhinoReason.Missing).Subject);
               })
               from changed in before.Compare(after, values)
               from reversed in after.Compare(before, values.SetItem(cost, Garden.TreeFromList([13d, 5d])))
               from equal in before.Compare(after, values.SetItem(cost, Garden.TreeFromList([3d, 5d])))
               select (changed, reversed, equal);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task EvaluatingNamedInputsInReverseOrderMatchesAnIndependentlyWiredDefinition()
        => Gen.Int[1, 999].Select(Gen.Int[1, 999]).Array[1, 16].SampleAsync(static async pairs => {
            double[] differences = [.. pairs.Select(static pair => (double)pair.Item1)];
            Tree<double> costs = Garden.TreeFromList(pairs.Select(static pair => (double)pair.Item2));
            Tree<double> totals = Garden.TreeFromList(pairs.Select(static pair => (double)(pair.Item1 + pair.Item2)));
            (double[] direct, double[] named) = await RhinoHost.RunAsync((
                from wired in DocumentSolutions.Solve<Subtraction>([totals, costs])
                from expected in IO.lift(wired.Output<double>(cancellationToken: TestContext.Current.CancellationToken))
                from graph in Definition.With<Subtraction>()
                let gross = new Listen { UserName = "total", ClusterInput = true }
                let cost = new Listen { UserName = "cost", ClusterInput = true }
                let net = new Shout { UserName = "net", ClusterOutput = true }
                from built in graph.Document.Edit(("Build", "Balance"),
                    DocumentEdit.Place(gross, PointF.Empty),
                    DocumentEdit.Place(cost, new PointF(0, 140)),
                    DocumentEdit.Place(net, new PointF(400, 70)),
                    DocumentEdit.Connect(gross, graph.Component.Parameters.Input(0)),
                    DocumentEdit.Connect(cost, graph.Component.Parameters.Input(1)),
                    DocumentEdit.Connect(graph.Component.Parameters.Output(0), net))
                from evaluated in graph.Document.Evaluate(Map<string, ITree>((cost.UserName, costs), (gross.UserName, totals)))
                select (expected.AllItems.ToArray(), evaluated.Outputs[net.UserName].AllItems.Cast<double>().ToArray())).Bracket());
            Assert.Equal(differences, direct);
            Assert.Equal(differences, named);
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SimultaneousEvaluationsDoNotShareInputsOrReplaceTheOriginalDefinition() {
        await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([53d]), Garden.TreeFromList([3d]))
            let inlet = new Listen { UserName = nameof(Listen), ClusterInput = true }
            let outlet = new Shout { UserName = nameof(Shout), ClusterOutput = true }
            from wired in graph.Document.Edit(("Name", "Ports"),
                DocumentEdit.Place(inlet, PointF.Empty),
                DocumentEdit.Place(outlet, new PointF(400, 0)),
                DocumentEdit.Connect(inlet, graph.Component.Parameters.Input(0)),
                DocumentEdit.Connect(graph.Component.Parameters.Output(0), outlet))
            from results in IO.liftAsync(() => Fixtures.TogetherAsync(
                () => EvaluateAsync(graph.Document, 13d),
                () => EvaluateAsync(graph.Document, 71d)))
            from detached in graph.Document.Edit(("Detach", nameof(Listen)),
                DocumentEdit.Disconnect(new WireEnds(inlet.InstanceId, graph.Component.Parameters.Input(0).InstanceId)))
            from original in Definition.Solved<double>(graph)
            from observed in IO.lift(() => {
                Assert.Equal([10d, 68d], results);
                Assert.Equal([50d], original);
            })
            select unit).Bracket());

        static async Task<double> EvaluateAsync(Document document, double value) {
            (Map<string, ITree> outputs, SolutionReport report) = await RhinoHost.RunAsync(
                document.Evaluate(Map<string, ITree>((nameof(Listen), Garden.TreeFromList([value])))));
            _ = report.Valid().ThrowIfFail();
            return Assert.IsType<double>(Assert.Single(outputs[nameof(Shout)].AllItems));
        }
    }

    public static TheoryData<string[], string[], RhinoReason, string> AmbiguousPorts
        => new() {
            { ["a", "a"], ["c", "d"], RhinoReason.Repeated, "a" },
            { ["a", "b"], ["c", "c"], RhinoReason.Repeated, "c" },
            { ["A", "b"], ["c", "d"], RhinoReason.Missing, "a" },
        };

    [Theory]
    [MemberData(nameof(AmbiguousPorts), DisableDiscoveryEnumeration = true)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task EvaluationNamesTheAmbiguousOrUnknownPort(string[] inputs, string[] outputs, RhinoReason reason, string offending) {
        Fin<SolutionReport> result = await RhinoHost.RunSafeAsync((
            from document in GrasshopperHost.Inert
            from placed in document.Edit(("Place", "Ports"), [
                .. inputs.Select(static name => DocumentEdit.Place(new Listen { UserName = name, ClusterInput = true }, PointF.Empty)),
                .. outputs.Select(static name => DocumentEdit.Place(new Shout { UserName = name, ClusterOutput = true }, PointF.Empty)),
            ])
            from evaluated in document.Evaluate(Map<string, ITree>(("a", Garden.TreeFromList([1d]))))
            select evaluated.Report).Bracket());
        Assert.Equal(offending, Expect.FailedReason(result, reason).Subject);
    }
}
