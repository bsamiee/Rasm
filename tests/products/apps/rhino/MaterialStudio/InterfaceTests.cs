using System.Drawing;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Sessions;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class InterfaceTests(Fixtures fixtures) {
    private static readonly Key s_sheet = new Key.Slot("Tools");
    private static readonly Key s_bar = MaterialBar.Overlay.Key;

    private static SKRect Placed(Presentation shown, Key pane) => Assert.Single(shown.Panes, held => held.Key == pane).Frame;

    // --- [TOOLS]

    [Fact]
    public async Task AToolOpenedFromAClosedSheetIsStillTheOneOpenAfterTheLayoutIsReadAgain() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SessionLayout layout = await RhinoHost.RunAsync((
            from drafted in StudioState.Bring(doc, static bench => bench.With(Studio.Drafted("Hand")))
            from shown in StudioPanel.Interface.Show(doc)
            from found in StudioPanel.Open(doc, StudioTools.Find)
            from closed in StudioPanel.Close(doc)
            from placed in StudioPanel.Open(doc, StudioTools.Place)
            from settled in MainLoop.Turn
            from state in shown.Session.Shown
            select state.Layout).OnMainThread);
        Assert.Equal((StudioTools.Place, PanelState.Undocked), (layout.Tool, layout.Panel));
    }

    [Theory]
    [InlineData(-10d, "Sand-faced red multi, 65 mm, weathered east elevation")]
    [InlineData(8d, "آجر قرمز ماسه‌ای با بندکشی فرورفته و لبه‌های ساییده")]
    public async Task InAQuarterOfALaptopScreenTheSheetLeavesTheWallInViewAndTheBarStillNamesTheDraftAndOffersApply(double x, string name) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (SKRect bar, SKRect sheet, SKRect view, Seq<AccessibilityNode> spoken) = await RhinoHost.RunAsync((
            from quarter in RhinoHost.View(doc, nameof(InterfaceTests), DefinedViewportProjection.Top, new Size(540, 330))
            from framed in Calls.Accepted(() => quarter.ActiveViewport.ZoomBoundingBox(new BoundingBox(-12d, -6d, 0d, 12d, 6d, 3d)))
            from active in IO.lift(() => { doc.Views.ActiveView = quarter; })
            from wall in Studio.Wall(doc, x)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            from drafted in StudioState.Bring(doc, bench => bench.With(Studio.Drafted(name)))
            from shown in StudioPanel.Interface.Show(doc)
            from opened in StudioPanel.Open(doc, StudioTools.Place)
            from settled in MainLoop.Turn
            from panes in shown.Session.Presented
            from observed in shown.Session.Observed
            select (Placed(panes, s_bar), Placed(panes, s_sheet), observed.View.Stage.Active.Map(static region => region.Frame).IfNone(SKRect.Empty),
                panes.Find(s_bar).Map(static pane => pane.Accessibility.Flattened).IfNone([]))).OnMainThread);
        Assert.Equal(double.Sign(-x), float.Sign(sheet.MidX - view.MidX));
        Assert.InRange(sheet.Height, 0f, view.Height * 2f / 3f);
        Assert.True(view.Contains(bar));
        Assert.False(bar.IntersectsWith(sheet));
        Assert.All([$"{name}, Draft", "This object, 1", "Apply"], label => Assert.Contains(spoken, node =>
            node.Properties.Label == Some(label) && node.VisibleFrame.Exists(static frame => frame is { Width: > 0f, Height: > 0f })));
    }
}
