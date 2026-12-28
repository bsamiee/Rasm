using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Standard;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Dispatch : IDefined<ObjectDefinition> {
    private static readonly Port<int> s_start = Port.Of<int>(Side.Input, "start");
    private static readonly Port<int> s_thread = Port.Of<int>(Side.Output, "Thread");
    private static readonly Port<int> s_station = Port.Of<int>(Side.Output, "Station");

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x3c26401c, 0xc4ed, 0x445e, 0xab, 0xa4, 0xb8, 0xb7, 0x41, 0x66, 0x7a, 0xd7),
        PortSet.Of([s_start], [s_thread, s_station], static at =>
            from start in at.Read(s_start)
            from thread in at.Write(s_thread, Environment.CurrentManagedThreadId)
            from station in at.Write(s_station, start + at.Index)
            select unit)) {
        Threading = ThreadingState.UiSingleThreaded,
    };
}

internal sealed class Precision : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xf341ccc5, 0x740b, 0x43cf, 0xab, 0xdc, 0x1c, 0x8b, 0xee, 0x97, 0xf7, 0x41),
        static (double scale, Tolerances tolerances) => (scale * tolerances.Absolute, scale * tolerances.Relative));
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

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class SolvingTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARelativePinWithoutAnAbsolutePinCanOverrideAndThenRestoreTheDocumentTolerance() {
        RhinoDoc model = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from configured in IO.lift(() => (model.ModelAbsoluteTolerance, model.ModelRelativeTolerance) = (0.0078125, 0.03125)).OnMainThread
            from graph in Definition.With<Precision>(Garden.TreeFromList([1d]))
            let pin = new RelativeTolerancePin()
            let tolerances = fun(() => (Assert.Single(Definition.Output<double>(graph.Component).AllItems), Assert.Single(Definition.Output<double>(graph.Component, 1).AllItems)))
            from pinned in DocumentEdit.Apply(graph.Document, ("Set", "Tolerance"),
                new DocumentEdit.Place(new ObjectSource.Instance(pin), PointF.Empty),
                new DocumentEdit.Assign(pin, Garden.TreeFromList([0.125])),
                new DocumentEdit.Change(new ObjectQuery.Ids(graph.Component.InstanceId), new ObjectChange.Pinned(pin.InstanceId)))
            from first in DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless)
            from overridden in IO.lift(tolerances)
            from reset in DocumentEdit.Apply(graph.Document, ("Reset", "Tolerance"), new DocumentEdit.Assign(pin, Garden.TreeFromList([-1d])))
            from second in DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless)
            from restored in IO.lift(tolerances)
            from observed in IO.lift(() => Assert.Equal(((configured.ModelAbsoluteTolerance, 0.125), configured), (overridden, restored)))
            select unit).Bracket());
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnInertSolveStartedOnRhinosMainThreadRunsEveryUiIterationWithItsOwnIndex() {
        int main = await RhinoHost.RunAsync(IO.lift(static () => Environment.CurrentManagedThreadId).OnMainThread);
        (int[] threads, int[] stations) = await RhinoHost.RunAsync((
            from graph in Definition.With<Dispatch>(Garden.TreeFromList([13, -7, 29]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless).OnMainThread
            select (Definition.Output<int>(graph.Component).AllItems.ToArray(), Definition.Output<int>(graph.Component, 1).AllItems.ToArray())).Bracket());
        Assert.Equal([main, main, main], threads);
        Assert.Equal([13, -6, 31], stations);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AShortWholeSolutionReportsTheMismatchBeforePublishingAnyPrefix()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Truncated>(Garden.TreeFromList([17, 23, 37]))
            from report in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Message error = Assert.Single(graph.Component.State.Data.Messages.Errors);
                Assert.Contains(RhinoReason.Mismatched.Message, error.Text, StringComparison.Ordinal);
                Assert.True(graph.Component.Parameters.Output(0).State.Data.Tree() is null or { ItemCount: 0 });
                _ = Expect.FailedReason(report.Valid(), RhinoReason.Unfinished);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ApplyingAWarningRemedyRecalculatesItsOwnerAndUndoBringsTheWarningBack()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Trim>(Garden.TreeFromList([7]), Garden.TreeFromList([13]))
            from initial in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let warning = Assert.Single(initial.Messages, static row => row.Message.Level is MessageLevel.Warning)
            from applied in IO.lift(() => {
                Assert.Same(graph.Component, warning.Object);
                Assert.Single(warning.Message.Actions).Delegate(warning.Object, warning.Message);
            }).OnMainThread
            from repaired in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let remaining = Assert.Single(Definition.Output<int>(graph.Component).AllItems)
            from undone in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from restored in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal(7, remaining);
                Assert.DoesNotContain(repaired.Messages, static row => row.Message.Level is MessageLevel.Warning);
                Assert.Equal(0, Assert.Single(Definition.Output<int>(graph.Component).AllItems));
                Assert.Same(graph.Component, Assert.Single(restored.Messages, static row => row.Message.Level is MessageLevel.Warning).Object);
            })
            select unit).Bracket());

    public static TheoryData<IndexModifier, int, int[]> Boundaries
        => new() {
            { IndexModifier.Clip, 4, [0, 0, 0, 3, 3, 3] },
            { IndexModifier.Wrap, 4, [3, 3, 0, 3, 0, 1] },
            { IndexModifier.Ping, 4, [1, 1, 0, 3, 2, 3] },
            { IndexModifier.Ping, 1, [0, 0, 0, 0, 0, 0] },
        };

    [Theory]
    [MemberData(nameof(Boundaries))]
    public void IndicesOutsideBothEndsRespectTheChosenBoundaryAndKeepDuplicates(IndexModifier modifier, int length, int[] expected)
        => Assert.Equal(expected, new Indexing([-5, -1, 0, 3, 4, 9], modifier).Within(length).ThrowIfFail());

    [Fact]
    public void UnmodifiedIndicesReportBothInvalidPositionsInRequestOrder() {
        Indexing requested = new([4, 1, -1, 3], IndexModifier.None);
        Seq<Fault<RhinoReason>> faults = requested.Within(4).RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.All(faults, static fault => Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason));
        Assert.Equal([(4, IndexModifier.None, 4), (-1, IndexModifier.None, 4)],
            faults.Map(static fault => Assert.IsType<(int, IndexModifier, int)>(fault.Subject)));
    }
}
