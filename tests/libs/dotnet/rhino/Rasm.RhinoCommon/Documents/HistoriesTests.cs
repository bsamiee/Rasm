using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.DocObjects;
using Xunit;
#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.PlugIns.Commands;
#endif

namespace Rasm.RhinoCommon.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HistoriesTests {
    private sealed class Construction : Command {
        public override string EnglishName => nameof(Construction);

        protected override Result RunCommand(RhinoDoc doc, RunMode mode) => throw new InvalidOperationException();
    }

    [Fact]
    public async Task AnInvalidSecondHistoryResultReleasesBothPairsBeforeRecordingOrPlacingTheFirst() {
        (Fin<Seq<Guid>> outcome, int placed, (bool First, bool Second, bool Attributes) released) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new Point(Point3d.Origin))
            from second in use(static () => new LineCurve(Point3d.Origin, Point3d.Origin))
            from attributes in use(static () => new ObjectAttributes())
            let definition = new HistoryDefinition<int>(1, HistoryKey.Int, _ => IO.pure(Seq(new GeometryPair(first, Some(attributes)), new GeometryPair(second, None))))
            from result in definition.Run(doc, new Construction(), 7).Try().Run().As()
            select (result, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()), (first.Disposed, second.Disposed, attributes.Disposed))));

        Fault<RhinoReason> failure = Expect.FailedReason(outcome, RhinoReason.Invalid);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(ObjectType.Curve, failure.Subject);
        Assert.Equal(0, placed);
        Assert.Equal((true, true, true), released);
    }

    [Fact]
    public async Task AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds() {
        Error failure = Error.New(nameof(AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds));
        (Fin<Unit> result, bool resumed) = await RhinoHost.RunOnMainThreadAsync(
            from initial in Scopes.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, value: true)
            from paused in Histories.PauseReplay(
                from inner in Histories.PauseReplay(IO.fail<Unit>(failure)).Try().Run().As()
                from stillPaused in IO.lift(static () => Assert.False(HistorySettings.UpdateEnabled))
                from propagated in IO.lift(inner)
                select propagated).Try().Run().As()
            select (paused, HistorySettings.UpdateEnabled));
        Assert.Same(failure, result.RequireFailure());
        Assert.True(resumed);
    }
}

#if !WINDOWS
[SupportedOSPlatform("macos")]
public sealed class BrokenHistoryTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TransformingAHistoryChildCountsOneBreakUntilTheCountIsConsumed() {
        (int observed, int consumed, int remaining) = await RhinoHost.InDocumentAsync(fixtures, static doc =>
            from cleared in Histories.Broken(reset: true)
            from curve in IO.lift(() => doc.Objects.AddLine(Point3d.Origin, new Point3d(4, 0, 0)))
            from deselected in IO.lift(doc.Objects.UnselectAll)
            from recording in Scopes.Changed(static () => HistorySettings.RecordNextCommand, static next => HistorySettings.RecordNextCommand = next, value: true)
            let next = RhinoObject.NextRuntimeSerialNumber
            from extruded in new Macro("ExtrudeCrv", [MacroStep.Word("SelID"), MacroStep.Of(curve), MacroStep.Enter, 5d]) { Entry = MacroEntry.Input, Scripted = true }.Completed(doc)
            from child in IO.lift(() => Assert.Single(Assert.IsType<RhinoObject[]>(doc.Objects.AllObjectsSince(next - 1)), static row => row.HasHistoryRecord()).Id).OnMainThread
            from prior in SelectionSet.Previous(doc)
            from changed in SelectionSet.LastChanged(doc)
            from identified in IO.lift(() => {
                Assert.Equal(SelectionSet.OfObjects([curve]), prior);
                Assert.Equal(SelectionSet.OfObjects([child]), changed);
            })
            from moved in Calls.Accepted(() => doc.Objects.Transform(child, Transform.Translation(0, 0, 1), deleteOriginal: true) != Guid.Empty).OnMainThread
            from kept in Histories.Broken()
            from taken in Histories.Broken(reset: true)
            from left in Histories.Broken()
            from drag in Histories.ReportBroken(doc, drag: true)
            select (kept, taken, left), RhinoProcess.Bound());
        Assert.Equal((1, 1, 0), (observed, consumed, remaining));
    }
}
#endif
