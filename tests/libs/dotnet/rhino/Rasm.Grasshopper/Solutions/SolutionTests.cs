using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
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
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task CancellingTheCallerStopsTheFunctionThatIsRunningAndTheDocumentSolvesAgain()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Grained>(Garden.TreeFromList([51]))
            from phases in IO.lift(static () => Atom(Seq<SolutionPhase>()))
            from watched in graph.Document.Finished().Subscribe(report => ignore(phases.Swap(held => held.Add(report.Phase))))
            from solving in Scopes.Forked(graph.Document.Solve(SolutionMode.Headless))
            from begun in Grained.Begun(51)
            from cancelled in solving.Cancel
            from outcome in solving.Await.Try().Run().As()
            from stopped in Grained.Stopped(51)
            from released in IO.lift(static () => Grained.Step(51).Finer.SetResult(510))
            from recovered in Definition.Solved<int>(graph)
            from observed in IO.lift(() => {
                Assert.True(outcome.RequireFailure().Is(Errors.Cancelled));
                Assert.True(stopped);
                Assert.Equal([SolutionPhase.Cancelled, SolutionPhase.Completed], phases.Value);
                Assert.Equal([510], recovered);
            })
            select unit).Bracket());

    // --- [REPORTS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ACompletedSolutionKeepsEachRefusalWithTheNameOfTheComponentThatProducedIt()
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
                Assert.Equal((report.Id, SolutionPhase.Completed), refusal.Subject);
                Assert.Equal([("Header", $"41 {RhinoReason.Invalid.Message}"), ("Sill", $"73 {RhinoReason.Invalid.Message}")],
                    Assert.Single(refusal.Inner.ToSeq()).Failures<Fault<RhinoReason>>()
                        .Map(static leaf => Assert.IsType<(string Owner, string Reason)>(leaf.Subject))
                        .OrderBy(static leaf => leaf.Owner, StringComparer.Ordinal));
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
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SimultaneousEvaluationsReadTheirOwnNamedInputsAndLeaveTheDefinitionUnsolved() {
        await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let total = new Listen { UserName = "total", ClusterInput = true }
            let cost = new Listen { UserName = "cost", ClusterInput = true }
            let net = new Shout { UserName = "net", ClusterOutput = true }
            from built in graph.Document.Edit(("Build", "Balance"),
                DocumentEdit.Place(total, PointF.Empty),
                DocumentEdit.Place(cost, new PointF(0, 140)),
                DocumentEdit.Place(net, new PointF(400, 70)),
                DocumentEdit.Connect(total, graph.Component.Parameters.Input(0)),
                DocumentEdit.Connect(cost, graph.Component.Parameters.Input(1)),
                DocumentEdit.Connect(graph.Component.Parameters.Output(0), net))
            from balances in IO.liftAsync(() => Fixtures.TogetherAsync(
                () => EvaluateAsync(graph.Document, 13d, 3d),
                () => EvaluateAsync(graph.Document, 71d, 5d)))
            from observed in IO.lift(() => {
                Assert.Equal([10d, 66d], balances);
                _ = Expect.FailedReason(graph.Component.Parameters.Output(0).Solved<double>(TestContext.Current.CancellationToken), RhinoReason.Missing);
            })
            select unit).Bracket());

        static async Task<double> EvaluateAsync(Document document, double total, double cost)
            => Assert.IsType<double>(Assert.Single((await RhinoHost.RunAsync(document.Evaluate(
                Map<string, ITree>(("cost", Garden.TreeFromList([cost])), ("total", Garden.TreeFromList([total])))))).Outputs["net"].AllItems));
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

    // --- [FILES]

    [Fact]
    public async Task ATruncatedDefinitionIsReportedAsUnreadable() {
        Fin<Document> failed = await RhinoHost.RunSafeAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]), Garden.TreeFromList([5d]))
            let archive = GrasshopperIO.DataBase.Node.Create(nameof(Document))
            from stored in IO.lift(() => graph.Document.Store(archive, FileContents.Objects))
            let bytes = GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null)
            from broken in use(() => new MemoryStream(bytes, 0, bytes.Length / 2, writable: false))
            from reopened in Document.Open(broken)
            select reopened).Bracket());
        _ = Expect.FailedReason(failed, RhinoReason.Unreadable);
    }

    // --- [SETUP]

    private static IO<IO<Unit>> Paused
        => from entered in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
           from release in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
           from pause in Scopes.Forked(DocumentSolutions.Paused([], IO.liftAsync(environment => {
               entered.SetResult();
               return release.Task.WaitAsync(environment.Token).ToUnit();
           })))
           from begun in IO.liftAsync(environment => entered.Task.WaitAsync(environment.Token).ToUnit())
           select IO.lift(release.SetResult) >> pause.Await;
}
