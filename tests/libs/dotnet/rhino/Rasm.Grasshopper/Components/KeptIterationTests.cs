using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Batched : IDefined<ObjectDefinition> {
    private static readonly Atom<int> s_calls = Atom(0);

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x8b6081c1, 0x4eaf, 0x44ee, 0xa8, 0x5b, 0x2d, 0x10, 0x3d, 0x79, 0xdf, 0x17),
        static (Seq<Iteration<int>> panels) => {
            int call = s_calls.Swap(static count => count + 1);
            return panels.Map(Fin<(int Call, int Sent, int Panel)> (panel) => Fault.Unless(panel.Input is not 0, RhinoReason.Invalid, panel.Input)
                .Map(_ => (call, panels.Count, panel.Input))).Strict();
        }) {
        KeepsIterations = true,
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class KeptIterationTests {
    [Fact]
    public Task AFunctionOverAllPanelsIsSentTheChangedOnesInOneCallAndARefusedOneLeavesTheOthersStanding()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Batched>(Garden.TreeFromList([3, 0, 5, 8]))
            from first in graph.Document.Solve(SolutionMode.Headless)
            from before in IO.lift(() => {
                Tree<int> calls = Definition.Output<int>(graph.Component);
                int call = calls.NonNullItems.First();
                Assert.Equal([call, call, call], calls.NonNullItems);
                Assert.Equal([4, 4, 4], Definition.Output<int>(graph.Component, 1).NonNullItems);
                Assert.Equal([3, 5, 8], Definition.Output<int>(graph.Component, 2).NonNullItems);
                Assert.Single(Definition.Messages(first, MessageLevel.Error));
                return call;
            }).OnMainThread
            from changed in graph.Document.Edit(("Revise", "Panels"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([3, 4, 6, 8])))
            from second in graph.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal([before, before + 1, before + 1, before], Definition.Output<int>(graph.Component).AllItems);
                Assert.Equal([4, 2, 2, 4], Definition.Output<int>(graph.Component, 1).AllItems);
                Assert.Equal([3, 4, 6, 8], Definition.Output<int>(graph.Component, 2).AllItems);
                Assert.Empty(Definition.Messages(second, MessageLevel.Error));
            }).OnMainThread
            select unit).Bracket());

    [Fact]
    public Task MovingEqualPanelsAcrossBranchesReusesTheirOwnMarksAndOnlyTheRevisedMarkIsSolvedAgain()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Batched>(Garden.TreeFromList([7, 7, 9], [new(("Mark", "A")), new(("Mark", "B")), MetaData.Empty]))
            from first in Definition.Solved<int>(graph)
            let revision = Garden.TreeFromArrays([[7, 9], [7]], [[new(("Mark", "B")), MetaData.Empty], [new(("Mark", "C"))]])
            from changed in graph.Document.Edit(("Sort", "Panels"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), revision))
            from second in graph.Document.Solve(SolutionMode.Headless)
            from accepted in IO.lift(second.Valid())
            from observed in IO.lift(() => {
                int call = first[0];
                Assert.Equal([call, call, call], first);
                Tree<int> calls = Definition.Output<int>(graph.Component);
                Assert.Equal(revision.Paths, calls.Paths);
                Assert.Equal([[call, call], [call + 1]], calls.AllTwigs.Select(static twig => twig.NonNullItems.ToArray()));
                Assert.Equal([3, 3, 1], Definition.Output<int>(graph.Component, 1).AllItems);
                Assert.Equal([7, 9, 7], Definition.Output<int>(graph.Component, 2).AllItems);
            }).OnMainThread
            let sorted = Garden.TreeFromArrays([[7, 7], [9]], [[new(("Mark", "C")), new(("Mark", "B"))], [MetaData.Empty]])
            from moved in graph.Document.Edit(("Sort", "Panels"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), sorted))
            from retained in Definition.Solved<int>(graph)
            from reordered in IO.lift(() => {
                Assert.Equal([first[0] + 1, first[0], first[0]], retained);
                Assert.Equal([1, 3, 3], Definition.Output<int>(graph.Component, 1).AllItems);
                Assert.Equal([7, 7, 9], Definition.Output<int>(graph.Component, 2).AllItems);
                Assert.Equal(sorted.Paths, Definition.Output<int>(graph.Component, 2).Paths);
            }).OnMainThread
            select unit).Bracket());
}
