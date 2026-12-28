using System.Drawing;
using MaterialStudio.Interface;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Mounting;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class InterfaceTests(Fixtures fixtures) {
    private static readonly Key s_sheet = new Key.Slot("Tools");
    private static readonly Key s_bar = MaterialBar.Overlay.Key;

    private static IO<Guid> Wall(RhinoDoc doc, double x, Func<ObjectAttributes, ObjectAttributes>? worn = null)
        => IO.lift(() => {
            using ObjectAttributes attributes = doc.CreateDefaultAttributes();
            using Brep wall = new Box(Plane.WorldXY, new Interval(x, x + 2d), new Interval(-1d, 1d), new Interval(0d, 3d)).ToBrep();
            return doc.Objects.AddBrep(wall, (worn ?? identity)(attributes));
        });

    private static IO<Unit> Take(RhinoDoc doc, string name)
        => StudioState.Bring(doc, bench => bench.With(new Subject.Draft(Guid.NewGuid(), new PhysicalMaterial(), Some(name))));

    private static IO<RhinoView> Quarter(RhinoDoc doc)
        => from view in RhinoHost.View(doc, nameof(InterfaceTests), DefinedViewportProjection.Top, new Size(540, 330))
           from framed in Calls.Accepted(() => view.ActiveViewport.ZoomBoundingBox(new BoundingBox(-12d, -6d, 0d, 12d, 6d, 3d)))
           from active in IO.lift(() => { doc.Views.ActiveView = view; })
           select view;

    private static SKRect Placed(Mount mount, Key pane) => Assert.Single(mount.Panes, held => held.Pane == pane).Frame;

    // --- [TOOLS]

    [Fact]
    public async Task AToolOpenedFromAClosedSheetIsStillTheOneOpenAfterTheLayoutIsReadAgain() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SessionLayout layout = await RhinoHost.RunAsync((
            from drafted in Take(doc, "Hand")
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
    [InlineData(-10d)]
    [InlineData(8d)]
    public async Task TheSheetOpensOnTheSideAwayFromTheSelectedWall(double x) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (SKRect sheet, SKRect view) = await RhinoHost.RunAsync((
            from quarter in Quarter(doc)
            from wall in Wall(doc, x)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from shown in StudioPanel.Interface.Show(doc)
            from opened in StudioPanel.Open(doc, StudioTools.Find)
            from settled in MainLoop.Turn
            from mount in shown.Session.Mounted
            select (Placed(mount, s_sheet), mount.Stage.Active.Map(static region => region.Frame).IfNone(SKRect.Empty))).OnMainThread);
        Assert.Equal(double.Sign(-x), float.Sign(sheet.MidX - view.MidX));
        Assert.InRange(sheet.Height, 0f, view.Height * 2f / 3f);
    }

    // --- [BAR]

    [Theory]
    [InlineData("Sand-faced red multi, 65 mm, weathered east elevation")]
    [InlineData("آجر قرمز ماسه‌ای با بندکشی فرورفته و لبه‌های ساییده")]
    public async Task ABarInAQuarterOfALaptopScreenStillNamesTheDraftAndOffersApply(string name) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (SKRect bar, SKRect sheet, SKRect view, Seq<AccessibilityNode> spoken) = await RhinoHost.RunAsync((
            from quarter in Quarter(doc)
            from wall in Wall(doc, -10d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from drafted in Take(doc, name)
            from shown in StudioPanel.Interface.Show(doc)
            from opened in StudioPanel.Open(doc, StudioTools.Place)
            from settled in MainLoop.Turn
            from mount in shown.Session.Mounted
            select (Placed(mount, s_bar), Placed(mount, s_sheet), mount.Stage.Active.Map(static region => region.Frame).IfNone(SKRect.Empty),
                mount.Spoken.Find(s_bar).Map(static tree => tree.Flattened).IfNone([]))).OnMainThread);
        Assert.True(view.Contains(bar));
        Assert.False(bar.IntersectsWith(sheet));
        Assert.All([$"{name}, Draft", "This object, 1", "Apply"], label => Assert.Contains(spoken, node =>
            node.Spoken.Label == Some(label) && node.VisibleFrame.Exists(static frame => frame is { Width: > 0f, Height: > 0f })));
    }

    // --- [REACH]

    [Fact]
    public async Task ALayerCountsEveryObjectThatWillFollowItAndNoneThatKeepsItsOwnMaterial() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (string caption, int count) = await RhinoHost.RunAsync((
            from selected in Wall(doc, 0d)
            from follower in Wall(doc, 4d)
            from own in Wall(doc, 8d, static attributes => {
                attributes.MaterialSource = ObjectMaterialSource.MaterialFromObject;
                return attributes;
            })
            from picked in Calls.Accepted(() => doc.Objects.Select(selected))
            from drafted in Take(doc, "Hand")
            from chosen in StudioState.Bring(doc, static bench => bench with { Reach = Some(Reach.Layers) })
            from state in StudioState.Read(doc)
            select (state.Reach.Caption(state), state.Reach.Count(state))).OnMainThread);
        Assert.Contains("Layer", caption, StringComparison.Ordinal);
        Assert.Equal(2, count);
    }

    [Fact]
    public async Task ABlockCountsItsPlacedWindowsAndNeverThePiecesInside() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (int one, int every) = await RhinoHost.RunAsync((
            from placed in IO.lift(() => {
                using ObjectAttributes attributes = new() { MaterialSource = ObjectMaterialSource.MaterialFromParent };
                using Brep left = new Box(Plane.WorldXY, new Interval(0d, 1d), new Interval(0d, 1d), new Interval(0d, 1d)).ToBrep();
                using Brep right = new Box(Plane.WorldXY, new Interval(1d, 2d), new Interval(0d, 1d), new Interval(0d, 1d)).ToBrep();
                int window = doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [left, right], [attributes, attributes]);
                _ = doc.Objects.AddInstanceObject(window, Transform.Translation(6d, 0d, 0d));
                return doc.Objects.AddInstanceObject(window, Transform.Identity);
            })
            from selected in Calls.Accepted(() => doc.Objects.Select(placed))
            from drafted in Take(doc, "Hand")
            from near in StudioState.Bring(doc, static bench => bench with { Reach = Some(Reach.Block) })
            from first in StudioState.Read(doc)
            from far in StudioState.Bring(doc, static bench => bench with { Reach = Some(Reach.EveryBlock) })
            from second in StudioState.Read(doc)
            select (first.Reach.Count(first), second.Reach.Count(second))).OnMainThread);
        Assert.Equal((1, 2), (one, every));
    }
}
