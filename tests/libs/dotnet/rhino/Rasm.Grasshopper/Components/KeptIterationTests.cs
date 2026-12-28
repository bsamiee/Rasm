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

internal sealed class Batched : IDefined<ObjectDefinition> {
    private static readonly Atom<int> s_calls = Atom(0);

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x8b6081c1, 0x4eaf, 0x44ee, 0xa8, 0x5b, 0x2d, 0x10, 0x3d, 0x79, 0xdf, 0x17),
        static (Seq<Iteration<int>> panels) => s_calls.Swap(static count => count + 1) switch {
            var call => panels.Map(Fin<(int Call, int Sent)> (panel) => Fault.Unless(panel.Input is not 0, RhinoReason.Invalid, panel.Input)
                .Map(_ => (call, panels.Count))).Strict(),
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
            let answers = fun(() => toSeq(Definition.Output<int>(graph.Component).NonNullItems).Zip(toSeq(Definition.Output<int>(graph.Component, 1).NonNullItems)).Strict())
            from first in graph.Document.Solve(SolutionMode.Headless)
            let before = answers()
            from second in Assigned(graph.Component, Garden.TreeFromList([3, 4, 6, 8])) >> graph.Document.Solve(SolutionMode.Headless)
            let after = answers()
            from observed in IO.lift(() => {
                int call = before[0].First;
                Assert.Equal([(call, 4), (call, 4), (call, 4)], before);
                Assert.Single(Definition.Messages(first, MessageLevel.Error));
                Assert.Equal([(call, 4), (call + 1, 2), (call + 1, 2), (call, 4)], after);
                Assert.Empty(Definition.Messages(second, MessageLevel.Error));
            })
            select unit).Bracket());

    private static IO<Unit> Assigned(Component component, params Seq<ITree> inputs)
        => IO.lift(() => {
            _ = inputs.AsIterable().Iter((tree, index) => {
                IParameter input = component.Parameters.Input(index);
                input.PersistentDataWeak = tree;
                input.Expire();
            });
            component.Expire();
        }).OnMainThread;
}
