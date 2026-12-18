using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Standard;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

internal sealed class Dispatch : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x3c26401c, 0xc4ed, 0x445e, 0xab, 0xa4, 0xb8, 0xb7, 0x41, 0x66, 0x7a, 0xd7),
        static (Solving at, int start) => (Thread: Environment.CurrentManagedThreadId, Station: start + at.Index)) {
        Threading = ThreadingState.UiSingleThreaded,
    };
}

internal sealed class Truncated : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x52d0f55d, 0xda99, 0x4c96, 0x97, 0xd1, 0xbb, 0xc1, 0x96, 0xed, 0xf5, 0xb0),
        static (Seq<Iteration<int>> stations) => stations.Tail.Map(static row => row.Input));
}

internal sealed class Trim : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x401a0c2b, 0xf84d, 0x41dc, 0xbf, 0xc6, 0x33, 0x2a, 0xd1, 0x39, 0x4a, 0x72),
        static (int stock, int waste) => IO.pure(stock >= waste
            ? new Reported<int>(stock - waste)
            : new Reported<int>(0, SolveNotice.Warning(nameof(waste)) with {
                Remedies = [new SolveRemedy(nameof(Trim), nameof(stock), static owner => IO.pure<Seq<DocumentEdit>>([
                    new DocumentEdit.Assign(Assert.IsType<Component>(owner, exactMatch: false).Parameters.Input(1), Garden.TreeFromList([0])),
                ]))],
            })));
}

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class SolvingTests {
    [Fact]
    public async Task EveryUiIterationRunsOnRhinosMainThreadAndKeepsItsOwnIndex() {
        int main = await RhinoHost.RunAsync(IO.lift(static () => Environment.CurrentManagedThreadId).OnMainThread);
        (int[] threads, int[] stations) = await RhinoHost.RunAsync((
            from graph in Definition.With<Dispatch>(Garden.TreeFromList([13, -7, 29]))
            from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
            select (Definition.Output<int>(graph.Component).AllItems.ToArray(), Definition.Output<int>(graph.Component, 1).AllItems.ToArray())).Bracket());
        Assert.Equal([main, main, main], threads);
        Assert.Equal([13, -6, 31], stations);
    }

    [Fact]
    public Task AShortWholeSolutionReportsTheMismatchBeforePublishingAnyPrefix()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Truncated>(Garden.TreeFromList([17, 23, 37]))
            from report in Solutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Message error = Assert.Single(graph.Component.State.Data.Messages.Errors);
                Assert.Contains(RhinoReason.Mismatched.Message, error.Text, StringComparison.Ordinal);
                Assert.True(graph.Component.Parameters.Output(0).State.Data.Tree() is null or { ItemCount: 0 });
                _ = Expect.FailedReason(report.Valid, RhinoReason.Unfinished);
            })
            select unit).Bracket());

    [Fact]
    public Task ApplyingAWarningRemedyRecalculatesItsOwnerAndUndoBringsTheWarningBack()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Trim>(Garden.TreeFromList([7]), Garden.TreeFromList([13]))
            from initial in Solutions.Solve(graph.Document, SolutionMode.Headless)
            let warning = Assert.Single(initial.Messages, static row => row.Message.Level is MessageLevel.Warning)
            from applied in IO.lift(() => {
                Assert.Same(graph.Component, warning.Object);
                Assert.Single(warning.Message.Actions).Delegate(warning.Object, warning.Message);
            }).OnMainThread
            from repaired in Solutions.Solve(graph.Document, SolutionMode.Headless)
            let remaining = Assert.Single(Definition.Output<int>(graph.Component).AllItems)
            from undone in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from restored in Solutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal(7, remaining);
                Assert.DoesNotContain(repaired.Messages, static row => row.Message.Level is MessageLevel.Warning);
                Assert.Equal(0, Assert.Single(Definition.Output<int>(graph.Component).AllItems));
                Assert.Same(graph.Component, Assert.Single(restored.Messages, static row => row.Message.Level is MessageLevel.Warning).Object);
            })
            select unit).Bracket());

    public static TheoryData<IndexModifier, int[]> Boundaries
        => new() {
            { IndexModifier.Clip, [0, 0, 0, 3, 3, 3] },
            { IndexModifier.Wrap, [3, 3, 0, 3, 0, 1] },
            { IndexModifier.Ping, [1, 1, 0, 3, 2, 3] },
        };

    [Theory]
    [MemberData(nameof(Boundaries))]
    public void IndicesOutsideBothEndsRespectTheChosenBoundaryAndKeepDuplicates(IndexModifier modifier, int[] expected)
        => Assert.Equal(expected, new Indexing([-5, -1, 0, 3, 4, 9], modifier).Within(4).ThrowIfFail());

    [Fact]
    public void UnmodifiedIndicesReportBothInvalidPositionsInRequestOrder() {
        Indexing requested = new([4, 1, -1, 3], IndexModifier.None);
        Seq<Fault<RhinoReason>> faults = requested.Within(4).RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.All(faults, static fault => Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason));
        Assert.Equal([(4, IndexModifier.None, 4), (-1, IndexModifier.None, 4)],
            faults.Map(static fault => Assert.IsType<(int, IndexModifier, int)>(fault.Subject)));
    }
}
