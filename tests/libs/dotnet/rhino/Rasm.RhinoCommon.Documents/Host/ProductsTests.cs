using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
#if !WINDOWS
using System.Runtime.Versioning;
using Rhino.DocObjects;
#endif
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

public sealed class ProductsTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AHeadlessScriptCannotFallThroughToTheActiveWindow() {
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (int before, Fin<Unit> result, int after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from count in IO.lift(() => active.Objects.Count)
            from result in Products.Script(doc, "_Line 0,0,0 10,0,0").Map(unit).Try().Run().As()
            select (count, result, active.Objects.Count)));
        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Error failure = Error.New(nameof(AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds));
        (Fin<Unit> result, bool resumed) = await RhinoHost.RunAsync((
            from initial in Products.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, true)
            from paused in Histories.Paused(doc, HistoryPause.Replay,
                from inner in Histories.Paused(doc, HistoryPause.Replay, IO.fail<Unit>(failure)).Try().Run().As()
                from stillPaused in IO.lift(static () => Assert.False(HistorySettings.UpdateEnabled))
                from propagated in IO.lift(inner)
                select propagated).Try().Run().As()
            select (paused, HistorySettings.UpdateEnabled)).Bracket().OnMainThread);
        Assert.Same(failure, result.RequireFailure());
        Assert.True(resumed);
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task TransformingAHistoryChildCountsOneBreakUntilTheCountIsConsumed() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (int observed, int consumed, int remaining) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleared in Histories.Broken(BrokenCount.Zeroed)
            from line in use(static () => new LineCurve(Point3d.Origin, new Point3d(4, 0, 0)))
            from curve in IO.lift(() => doc.Objects.AddCurve(line))
            from deselected in IO.lift(() => doc.Objects.UnselectAll())
            from selected in Products.Accepted(() => doc.Objects.Select(curve))
            from recording in Products.Changed(static () => HistorySettings.RecordNextCommand, static next => HistorySettings.RecordNextCommand = next, true)
            let next = RhinoObject.NextRuntimeSerialNumber
            from extruded in Products.Script(doc, "_-ExtrudeCrv 5")
            let child = Assert.Single(doc.Objects.AllObjectsSince(next - 1), static row => row.HasHistoryRecord())
            from moved in Products.Accepted(() => doc.Objects.Transform(child.Id, Transform.Translation(0, 0, 1), true) != Guid.Empty)
            from kept in Histories.Broken(BrokenCount.Kept)
            from taken in Histories.Broken(BrokenCount.Zeroed)
            from left in Histories.Broken(BrokenCount.Kept)
            select (kept, taken, left)));
        Assert.Equal((1, 1, 0), (observed, consumed, remaining));
    }
#endif
}
