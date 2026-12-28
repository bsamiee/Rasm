using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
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
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Stations : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xa366669e, 0xf63a, 0x431d, 0xb1, 0x86, 0x9a, 0xb8, 0x22, 0x4c, 0xb0, 0xe2),
        static (int station, Once<Tree<int>> scale, Once<Tree<int>> offset) =>
            station * scale.Value.NonNullItems.Sum() + offset.Value.NonNullItems.Sum());
}

internal sealed class ThreeOffsets : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x3620913b, 0xe54a, 0x4388, 0xbb, 0xa3, 0x1c, 0x63, 0x14, 0x7f, 0x11, 0x0d),
        static (Seq<Iteration<int>> stations) => stations.Take(3).Map(row => row.Input - stations[0].Input));
}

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

internal sealed class Trim : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x401a0c2b, 0xf84d, 0x41dc, 0xbf, 0xc6, 0x33, 0x2a, 0xd1, 0x39, 0x4a, 0x72),
        static (int stock, int waste) => IO.pure(stock >= waste
            ? new Reported<int>(stock - waste)
            : new Reported<int>(0, SolveNotice.Warning(nameof(waste)) with {
                Remedies = [new SolveRemedy(nameof(Trim), nameof(stock), static owner => IO.pure<Seq<DocumentEdit>>([
                    DocumentEdit.SetData(Assert.IsType<Component>(owner, exactMatch: false).Parameters.Input(1), Garden.TreeFromList([0])),
                ]))],
            })));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SolvingTests {

    // --- [ITERATIONS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task SameTypedSharedInputsStayDistinctAcrossIterationsAndAreReadAgainOnTheNextSolution()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Stations>(Garden.TreeFromList([2, -3, 5]), Garden.TreeFromArrays([[4], [3]]), Garden.TreeFromList([11]))
            from first in Definition.Solved<int>(graph)
            from changed in graph.Document.Edit(("Change", "Scale"), DocumentEdit.SetData(graph.Component.Parameters.Input(1), Garden.TreeFromList([-2])))
            from second in Definition.Solved<int>(graph)
            from observed in IO.lift(() => Assert.Equal((Seq(25, -10, 46), Seq(7, 17, 1)), (first, second)))
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AWholeSolutionUsesOneOriginAcrossBranchesAndReturnsEachOffsetToItsOwnSite()
        => Gen.Int[-5000, 5000].Select(Gen.Int[1, 1000], Gen.Int[1, 1000]).SampleAsync(static async (origin, rise, fall) => {
            Tree<int> stations = Garden.TreeFromArrays([[origin, origin + rise], [origin - fall]]);
            Tree<int> offsets = await RhinoHost.RunAsync(DocumentSolutions.Solve<ThreeOffsets>([stations]).Bind(static solved => IO.lift(solved.Output<int>())).Bracket());
            Assert.Equal(stations.Paths, offsets.Paths);
            Assert.Equal<int[]>([[0, rise], [-fall]], offsets.AllTwigs.Select(static twig => twig.NonNullItems.ToArray()));
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AShortWholeSolutionReportsTheMismatchBeforePublishingAnyPrefix()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<ThreeOffsets>([Garden.TreeFromList([17, 23, 37, 41])])
            from observed in IO.lift(() => {
                Assert.Contains(RhinoReason.Mismatched.Message, Assert.Single(Definition.Messages(solved.Report, MessageLevel.Error)).Text, StringComparison.Ordinal);
                Assert.True(solved.Component.Parameters.Output(0).State.Data.Tree() is null or { ItemCount: 0 });
                _ = Expect.FailedReason(solved.Report.Valid(), RhinoReason.Unfinished);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AnInertSolveStartedOnRhinosMainThreadRunsEveryUiIterationWithItsOwnIndex()
        => RhinoHost.RunAsync((
            from main in IO.lift(static () => Environment.CurrentManagedThreadId).OnMainThread
            from graph in Definition.With<Dispatch>(Garden.TreeFromList([13, -7, 29]))
            from solved in graph.Document.Solve(SolutionMode.Headless).OnMainThread
            from observed in IO.lift(() => {
                Assert.Equal([main, main, main], Definition.Output<int>(graph.Component).AllItems);
                Assert.Equal([13, -6, 31], Definition.Output<int>(graph.Component, 1).AllItems);
            })
            select unit).Bracket());

    [Fact]
    public async Task ParallelItemFailuresRetainTheirOriginalIndicesAndCausesEvenWhenValuesRepeat() {
        Error failures = await Solving.Each([4, 0, -2, 1, 0], static value => value switch {
            0 => IO.fail<int>(Fault.Of(RhinoReason.Missing, value)),
            < 0 => IO.fail<int>(Fault.Of(RhinoReason.OutOfRange, value)),
            _ => IO.pure(value),
        }).RequireFailureAsync();
        Assert.Equal([(1, RhinoReason.Missing), (2, RhinoReason.OutOfRange), (4, RhinoReason.Missing)],
            failures.Failures<Fault<RhinoReason>>().Map(static failure => {
                Assert.Equal(Some(RhinoReason.Failed), failure.Reason);
                Fault<RhinoReason> cause = Assert.IsType<Fault<RhinoReason>>(Assert.Single(failure.Inner.ToSeq()));
                return (Assert.Single(failure.Index.ToSeq()), Assert.Single(cause.Reason.ToSeq()));
            }));
    }

    // --- [CONDITIONS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARelativePinWithoutAnAbsolutePinCanOverrideAndThenRestoreTheDocumentTolerance()
        => RhinoHost.RunAsync(RhinoHost.Headless(static model =>
            from configured in IO.lift(() => (model.ModelAbsoluteTolerance, model.ModelRelativeTolerance) = (0.0078125, 0.03125))
            from graph in Definition.With<Precision>(Garden.TreeFromList([1d]))
            let pin = new RelativeTolerancePin()
            let tolerances = graph.Document.Solve(model, SolutionMode.Headless).Map(_ =>
                (Assert.Single(Definition.Output<double>(graph.Component).AllItems), Assert.Single(Definition.Output<double>(graph.Component, 1).AllItems)))
            from pinned in graph.Document.Edit(("Set", "Tolerance"),
                DocumentEdit.Place(pin, PointF.Empty), DocumentEdit.SetData(pin, Garden.TreeFromList([0.125])), DocumentEdit.Pin(pin, graph.Component))
            from overridden in tolerances
            from reset in graph.Document.Edit(("Reset", "Tolerance"), DocumentEdit.SetData(pin, Garden.TreeFromList([-1d])))
            from restored in tolerances
            from observed in IO.lift(() => Assert.Equal(((0.0078125, 0.125), (0.0078125, 0.03125)), (overridden, restored)))
            select unit));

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
        Seq<Fault<RhinoReason>> faults = new Indexing([4, 1, -1, 3], IndexModifier.None).Within(4).RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.All(faults, static fault => Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason));
        Assert.Equal([(4, IndexModifier.None, 4), (-1, IndexModifier.None, 4)],
            faults.Map(static fault => Assert.IsType<(int, IndexModifier, int)>(fault.Subject)));
    }

    // --- [NOTICES]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ApplyingAWarningRemedyRecalculatesItsOwnerAndUndoBringsTheWarningBack()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Trim>(Garden.TreeFromList([7]), Garden.TreeFromList([13]))
            from initial in graph.Document.Solve(SolutionMode.Headless)
            let warning = Assert.Single(initial.Messages, static row => row.Message.Level is MessageLevel.Warning)
            from applied in IO.lift(() => {
                Assert.Same(graph.Component, warning.Object);
                Assert.Single(warning.Message.Actions).Delegate(warning.Object, warning.Message);
            }).OnMainThread
            from repaired in graph.Document.Solve(SolutionMode.Headless)
            let remaining = Assert.Single(Definition.Output<int>(graph.Component).AllItems)
            from undone in graph.Document.Undo()
            from restored in graph.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal(7, remaining);
                Assert.DoesNotContain(repaired.Messages, static row => row.Message.Level is MessageLevel.Warning);
                Assert.Equal(0, Assert.Single(Definition.Output<int>(graph.Component).AllItems));
                Assert.Same(graph.Component, Assert.Single(restored.Messages, static row => row.Message.Level is MessageLevel.Warning).Object);
            })
            select unit).Bracket());
}
