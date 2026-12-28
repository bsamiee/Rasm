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

    internal static IO<Unit> Begun(int panel) => IO.liftAsync(environment => Step(panel).Begun.Task.WaitAsync(environment.Token).ToUnit());

    internal static IO<bool> Stopped(int panel) => IO.liftAsync(environment => Step(panel).Stopped.Task.WaitAsync(environment.Token));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class KeptIterationTests {

    // --- [KEEPING]

    [Fact]
    public Task OnlyAPanelWithNewInputsIsFormedAgainAndAFailedOneIsTriedOnEachSolve()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Numbered>(Garden.TreeFromList([3, 0, 5, 8]))
            from first in graph.Document.Solve(SolutionMode.Headless)
            let formed = Formed(graph.Component)
            from second in Changed(graph, Garden.TreeFromList([2, 3, 0, 5, 9]))
            let again = Formed(graph.Component)
            from observed in IO.lift(() => {
                Assert.Equal([2, 3, 5, 9], again.Keys.Order());
                Assert.Equal([3, 5], toSeq(again.Keys).Filter(panel => formed.Find(panel) == again.Find(panel)).Order());
                Assert.Single(Definition.Messages(second, MessageLevel.Error));
            })
            select unit).Bracket());

    [Fact]
    public Task ARebuiltCurveOfTheSameShapeIsTheSameInputAndANewGuideChangesEveryRail()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Traced>(Rails(1d, 2d), Rails(7d))
            let traced = fun(() => Definition.Output<int>(graph.Component).AllItems.ToArray())
            from first in graph.Document.Solve(SolutionMode.Headless)
            let original = traced()
            from rebuilt in Changed(graph, Rails(1d, 3d), Rails(7d))
            let edited = traced()
            from guided in Changed(graph, Rails(1d, 3d), Rails(9d))
            let all = traced()
            from observed in IO.lift(() => {
                Assert.Equal(original[0], edited[0]);
                Assert.True(edited[1] > original.Max());
                Assert.True(all.Min() > edited.Max());
            })
            select unit).Bracket());

    // --- [REFINEMENT]

    [Fact]
    public Task ANewInputStopsTheStepItReplacesAndEachFinerResultShowsAsSoonAsItsStepEnds()
        => RhinoHost.RunAsync((
            from graph in Active(21, 22)
            from coarse in graph.Document.Solve()
            from begun in Grained.Begun(21)
            from moved in Assigned(graph.Component, Garden.TreeFromList([23, 22])) >> graph.Document.Solve()
            from stopped in Grained.Stopped(21)
            from observed in IO.lift(() => {
                Assert.True(stopped);
                Assert.Equal([-23, -22], Definition.Output<int>(graph.Component).AllItems);
            })
            from refined in Shown(graph, [230, -22], static () => Grained.Step(23).Finer.TrySetResult(230))
            from finest in Shown(graph, [230, 220], static () => Grained.Step(22).Finer.TrySetResult(220))
            select unit).Bracket());

    [Fact]
    public Task ASolveNothingFollowsAnswersWithTheFinestResultAndWarnsWhereAStepFailed()
        => RhinoHost.RunAsync((
            from prepared in IO.lift(static () => {
                Grained.Step(31).Finer.SetResult(310);
                Grained.Step(32).Finer.SetException(Fault.Of(RhinoReason.Unfinished, 32).ToException());
            })
            from solved in DocumentSolutions.Solve<Grained>([Garden.TreeFromList([31, 32])])
            from finest in IO.lift(solved.Output<int>())
            from observed in IO.lift(() => {
                Assert.Equal([310, -32], finest.AllItems);
                Message warning = Assert.Single(solved.Report.Messages).Message;
                Assert.Equal(MessageLevel.Warning, warning.Level);
                Assert.Contains(RhinoReason.Unfinished.Message, warning.Text, StringComparison.Ordinal);
            })
            select unit).Bracket());

    [Fact]
    public Task ADisabledComponentLeavesTheDocumentAtRestWhenItsStepEnds()
        => RhinoHost.RunAsync((
            from graph in Active(41)
            let neighbor = Definition.Create<Numbered, Component>()
            from placed in IO.lift(() => Assert.True(graph.Document.Objects.Add(neighbor))).OnMainThread
            from coarse in graph.Document.Solve()
            from begun in Grained.Begun(41)
            from started in IO.lift(static () => Atom(0))
            from watched in graph.Document.Started().Subscribe(_ => ignore(started.Swap(static count => count + 1)))
            from disabled in IO.lift(() => { graph.Component.Activity = ObjectActivity.Disabled; }).OnMainThread
            from ended in IO.lift(static () => Grained.Step(41).Finer.SetResult(410)) >> Grained.Stopped(41)
            from solved in Assigned(neighbor, Garden.TreeFromList([1])) >> graph.Document.Solve()
            from again in Assigned(neighbor, Garden.TreeFromList([2])) >> graph.Document.Solve()
            from observed in IO.lift(() => Assert.Equal(2, started.Value))
            select unit).Bracket());

    // --- [SETUP]

    private static HashMap<int, int> Formed(Component component)
        => toHashMap(toSeq(Definition.Output<int>(component).NonNullItems).Zip(toSeq(Definition.Output<int>(component, 1).NonNullItems)));

    private static Tree<Curve> Rails(params double[] lengths)
        => Garden.TreeFromList(lengths.Select(static Curve (length) => new LineCurve(Point3d.Origin, new Point3d(length, 0d, 0d))));

    private static IO<SolutionReport> Changed((Document Document, Component Component) graph, params Seq<ITree> inputs)
        => Assigned(graph.Component, inputs) >> graph.Document.Solve(SolutionMode.Headless);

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
        => RhinoHost.Observed(graph.Document.Completed().Choose(_ =>
                Conversions.Present(Definition.Output<int>(graph.Component).AllItems.SequenceEqual(panels), unit)),
            IO.lift(() => Assert.True(release())));
}
