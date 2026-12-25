using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class FrameNoticeTests(Fixtures fixtures) {
    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task AnInvalidFrameRateRefusesTheDrawingBeforeTheBodyCanRun(double rate) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        ViewportDrawing drawing = new() { FrameRate = Some(rate) };
        await Expect.FailReasonAsync(RhinoHost.Bound(drawing.During(doc, new ViewportTarget.Active(), IO.fail<Unit>(Errors.Cancelled))),
            double.IsFinite(rate) ? RhinoReason.OutOfRange : RhinoReason.Invalid);
    }

    [Fact(Timeout = 30_000)]
    public async Task MaximizingADockedViewPublishesItsFinalFrameOnce() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in IO.lift(() => doc.Views.GetViewList(ViewTypeFilter.Model).First(static view => !view.Floating))
            from held in use(IO.lift(() => view.Maximized), original => IO.lift(() => { view.Maximized = original; }).OnMainThread)
            from docked in IO.lift(() => { view.Maximized = false; })
            from settled in MainLoop.Turn
            from initial in IO.lift(() => view.ScreenRectangle).OnMainThread
            let changes = Viewports.Framed(doc)
                .Choose(changed => Conversions.Present(changed.RuntimeSerialNumber == view.RuntimeSerialNumber, changed.ScreenRectangle))
            from frames in RhinoHost.Observed(changes.PerTurn(), IO.lift(() => { view.Maximized = true; }))
            from finished in IO.lift(() => {
                Assert.NotEqual(initial, view.ScreenRectangle);
                Assert.Equal(view.ScreenRectangle, Assert.Single(frames));
            }).OnMainThread
            select unit)).WaitAsync(TestContext.Current.CancellationToken);
    }
}
