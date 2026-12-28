using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Numbered : IDefined<ObjectDefinition> {
    private static readonly Atom<int> s_formed = Atom(0);

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x5a0e7c31, 0x2d94, 0x4f6b, 0x8e, 0x17, 0xc3, 0x40, 0x9b, 0x62, 0xd8, 0x05),
        static Fin<(int Panel, int Formed)> (int panel) => Fault.Unless(panel is not 0, RhinoReason.Invalid, panel)
            .Map(_ => (panel, s_formed.Swap(static count => count + 1)))) {
        KeepsIterations = true,
    };
}

internal sealed class Traced : IDefined<ObjectDefinition> {
    private static readonly Atom<int> s_traced = Atom(0);

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x91d3b8e6, 0x70fa, 0x4c25, 0xa4, 0x5d, 0x08, 0xe7, 0x31, 0xbc, 0x6f, 0x92),
        static (Curve rail, Once<Tree<Curve>> guides) => (Traced: s_traced.Swap(static count => count + 1), Guides: guides.Value.ItemCount)) {
        KeepsIterations = true,
    };
}

internal sealed record RefiningStep {
    internal TaskCompletionSource Begun { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal TaskCompletionSource<int> Finer { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal TaskCompletionSource<bool> Stopped { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal IO<int> Run
        => IO.liftAsync(async environment => {
            _ = Begun.TrySetResult();
            try {
                return await Finer.Task.WaitAsync(environment.Token);
            } finally {
                _ = Stopped.TrySetResult(environment.Token.IsCancellationRequested);
            }
        });
}

internal sealed class Grained : IDefined<ObjectDefinition> {
    private static readonly AtomHashMap<int, RefiningStep> s_steps = AtomHashMap<int, RefiningStep>();

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x3f8a62d5, 0xb41c, 0x4e90, 0x97, 0x2e, 0x5b, 0x0d, 0xf8, 0x14, 0xa6, 0x7c),
        static (int panel) => new Refined<int>(IO.pure(-panel), _ => Step(panel).Run));

    internal static RefiningStep Step(int panel) => s_steps.FindOrAdd(panel, static () => new RefiningStep());
}

internal sealed class KeptSolve : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xc27e4f19, 0x5a83, 0x4d06, 0xb2, 0x6a, 0xe1, 0x9c, 0x74, 0x3b, 0x50, 0xf8),
        static (int panel, Solving at) => panel + at.Index) { KeepsIterations = true };
}

internal sealed class RefinedUnderSolveToken : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x08b5d7a2, 0xe36f, 0x4812, 0x8c, 0xd9, 0x27, 0xf4, 0x1a, 0x85, 0x6e, 0xb0),
        static (int panel, CancellationToken token) => new Refined<int>(IO.pure(panel), held => IO.lift(() => token.IsCancellationRequested ? 0 : held)));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class KeptIterationTests {

    // --- [KEEPING]

    public static TheoryData<int[], int[]> Edits
        => new() {
            { [3, 5, 8], [3, 6, 8] },
            { [3, 5, 8], [2, 3, 5, 8] },
            { [3, 5, 8], [5, 8] },
            { [3, 0, 8], [3, 0, 9] },
        };

    [Theory]
    [MemberData(nameof(Edits))]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task OnlyAPanelWithNewInputsIsFormedAgain(int[] before, int[] after)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Numbered>(Garden.TreeFromList(before))
            from first in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let formed = Formed(graph.Component)
            from second in Changed(graph, Garden.TreeFromList(after))
            let again = Formed(graph.Component)
            let last = formed.Values.Fold(0, int.Max)
            from observed in IO.lift(() => {
                Assert.Equal(after.Where(static panel => panel is not 0).Order(), again.Keys.Order());
                Assert.All(again.AsIterable(), row => Assert.Equal(formed.Find(row.Key), Some(row.Value).Filter(count => count <= last)));
                Assert.Equal(after.Count(static panel => panel is 0), second.Messages.Count(static row => row.Message.Level is MessageLevel.Error));
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARebuiltCurveOfTheSameShapeIsTheSameInputAndANewGuideChangesEveryRail()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Traced>(Rails(1d, 2d), Rails(7d))
            from first in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let original = Definition.Output<int>(graph.Component).AllItems.ToArray()
            from rebuilt in Changed(graph, Rails(1d, 3d), Rails(7d))
            let edited = Definition.Output<int>(graph.Component).AllItems.ToArray()
            from guided in Changed(graph, Rails(1d, 3d), Rails(9d))
            let all = Definition.Output<int>(graph.Component).AllItems.ToArray()
            from observed in IO.lift(() => {
                Assert.Equal(original[0], edited[0]);
                Assert.True(edited[1] > original.Max());
                Assert.True(all.Min() > edited.Max());
            })
            select unit).Bracket());

    // --- [REFINEMENT]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AFinerResultReplacesTheCoarseOneInTheOpenDocument()
        => RhinoHost.RunAsync((
            from graph in Active(11, 12)
            from coarse in DocumentSolutions.Solve(graph.Document)
            from first in IO.lift(() => Assert.Equal([-11, -12], Definition.Output<int>(graph.Component).AllItems))
            from refined in Shown(graph, [110, -12], () => Grained.Step(11).Finer.TrySetResult(110))
            from finest in Shown(graph, [110, 120], () => Grained.Step(12).Finer.TrySetResult(120))
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ANewInputStopsTheStepItReplacesAndTheNextPanelStillGetsItsFinerResult()
        => RhinoHost.RunAsync((
            from graph in Active(21, 22)
            from coarse in DocumentSolutions.Solve(graph.Document)
            from begun in IO.liftAsync(static environment => Grained.Step(21).Begun.Task.WaitAsync(environment.Token).ToUnit())
            from moved in Assigned(graph.Component, Garden.TreeFromList([23, 22]))
            from solved in DocumentSolutions.Solve(graph.Document)
            from stopped in IO.liftAsync(static environment => Grained.Step(21).Stopped.Task.WaitAsync(environment.Token))
            from observed in IO.lift(() => {
                Assert.True(stopped);
                Assert.Equal([-23, -22], Definition.Output<int>(graph.Component).AllItems);
            })
            from refined in Shown(graph, [230, 220], static () => Grained.Step(23).Finer.TrySetResult(230) && Grained.Step(22).Finer.TrySetResult(220))
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ASolveNothingFollowsAnswersWithTheFinestResultAndWarnsWhereAStepFailed()
        => RhinoHost.RunAsync((
            from prepared in IO.lift(static () => {
                Assert.True(Grained.Step(31).Finer.TrySetResult(310));
                Assert.True(Grained.Step(32).Finer.TrySetException(Fault.Of(RhinoReason.Unfinished, 32).ToException()));
            })
            from graph in Definition.With<Grained>(Garden.TreeFromList([31, 32]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal([310, -32], Definition.Output<int>(graph.Component).AllItems);
                Assert.Contains(RhinoReason.Unfinished.Message, Assert.Single(solved.Messages).Message.Text, StringComparison.Ordinal);
                Assert.Equal(MessageLevel.Warning, solved.Messages[0].Message.Level);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ADisabledComponentLeavesTheDocumentAtRestWhenAStepEnds()
        => RhinoHost.RunAsync((
            from graph in Active(41)
            let neighbor = Definition.Create<Numbered, Component>()
            from placed in IO.lift(() => Assert.True(graph.Document.Objects.Add(neighbor))).OnMainThread
            from coarse in DocumentSolutions.Solve(graph.Document)
            from begun in IO.liftAsync(static environment => Grained.Step(41).Begun.Task.WaitAsync(environment.Token).ToUnit())
            from started in IO.lift(static () => Atom(0))
            from watched in DocumentSolutions.Started(graph.Document).Subscribe(_ => ignore(started.Swap(static count => count + 1)))
            from disabled in IO.lift(() => { graph.Component.Activity = ObjectActivity.Disabled; }).OnMainThread
            from released in IO.liftAsync(static async environment => {
                Assert.True(Grained.Step(41).Finer.TrySetResult(410));
                return await Grained.Step(41).Stopped.Task.WaitAsync(environment.Token);
            })
            from solved in Assigned(neighbor, Garden.TreeFromList([1])) >> DocumentSolutions.Solve(graph.Document)
            from again in Assigned(neighbor, Garden.TreeFromList([2])) >> DocumentSolutions.Solve(graph.Document)
            from observed in IO.lift(() => {
                Assert.False(released);
                Assert.Equal(2, started.Value);
            })
            select unit).Bracket());

    // --- [DECLARATIONS]

    public static TheoryData<Hosted, Type> Unkept
        => new() {
            { Hosting.Object<KeptSolve>(), typeof(KeptSolve) },
            { Hosting.Object<RefinedUnderSolveToken>(), typeof(RefinedUnderSolveToken) },
        };

    [Theory]
    [MemberData(nameof(Unkept), DisableDiscoveryEnumeration = true)]
    public Task AFunctionThatReachesTheSolveItselfRefusesToBeKept(Hosted declaration, Type marker)
        => RhinoHost.RunAsync(IO.lift(() => {
            Fault<RhinoReason> refusal = Assert.IsType<Hosted.Object>(declaration).Host().RequireFailure().Single<Fault<RhinoReason>>();
            Assert.Equal(Some(RhinoReason.Unsupported), refusal.Reason);
            Assert.Equal((marker, nameof(ComponentDefinition.KeepsIterations)), refusal.Subject);
        }));

    // --- [SETUP]

    private static HashMap<int, int> Formed(Component component)
        => toHashMap(toSeq(Definition.Output<int>(component).NonNullItems).Zip(toSeq(Definition.Output<int>(component, 1).NonNullItems)));

    private static Tree<Curve> Rails(params double[] lengths)
        => Garden.TreeFromList(lengths.Select(static Curve (length) => new LineCurve(Point3d.Origin, new Point3d(length, 0d, 0d))));

    private static IO<SolutionReport> Changed((Document Document, Component Component) graph, params Seq<ITree> inputs)
        => Assigned(graph.Component, inputs) >> DocumentSolutions.Solve(graph.Document, SolutionMode.Headless);

    private static IO<Unit> Assigned(Component component, params Seq<ITree> inputs)
        => IO.lift(() => {
            _ = inputs.AsIterable().Iter((tree, index) => {
                IParameter input = component.Parameters.Input(index);
                input.PersistentDataWeak = tree;
                input.Expire();
            });
            component.Expire();
        }).OnMainThread;

    private static IO<(Document Document, Component Component)> Active(params int[] panels)
        => from graph in Definition.With<Grained>(Garden.TreeFromList(panels))
           from activated in IO.lift(() => { graph.Document.State = DocumentState.Active; }).OnMainThread
           select graph;

    private static IO<Unit> Shown((Document Document, Component Component) graph, int[] panels, Func<bool> release)
        => RhinoHost.Observed(DocumentSolutions.Completed(graph.Document).Choose(_ =>
                Conversions.Present(Definition.Output<int>(graph.Component).AllItems.SequenceEqual(panels), unit)),
            IO.lift(() => Assert.True(release())));
}
