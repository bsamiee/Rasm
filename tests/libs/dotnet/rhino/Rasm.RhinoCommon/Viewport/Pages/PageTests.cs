using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport.Pages;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PageTests(Fixtures fixtures) {

    // --- [DETAILS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARepeatedOrMissingDetailRefusesTheArrangementBeforeTheFirstMove(bool duplicate) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid first = await RhinoHost.RunAsync(IO.lift(() => {
            RhinoPageView page = doc.Views.AddPageView(nameof(PageTests), 297, 210, setActive: true);
            Assert.NotNull(page);
            return Assert.IsType<DetailViewObject>(page.AddDetailView("Front", new Point2d(30, 20), new Point2d(100, 100), DefinedViewportProjection.Front)).Id;
        }).OnMainThread);
        IO<BoundingBox> bounds = IO.lift(() => Assert.IsType<DetailViewObject>(doc.Objects.FindId(first)).Geometry.GetBoundingBox(accurate: true)).OnMainThread;
        BoundingBox original = await RhinoHost.RunAsync(bounds);
        FrameArrangement arrangement = new FrameArrangement.Align([first, duplicate ? first : Guid.NewGuid()], PaperAxis.Horizontal, FrameAlignment.Start);

        await Expect.FailReasonAsync(Details.Arrange(doc, new BoundingBox(0, 0, 0, 297, 210, 0), arrangement).OnMainThread,
            duplicate ? RhinoReason.Repeated : RhinoReason.Missing);

        Assert.Equal(original, await RhinoHost.RunAsync(bounds));
    }

    [Theory]
    [InlineData(UnitSystem.Millimeters)]
    [InlineData(UnitSystem.Feet)]
    public async Task AnActiveEllipticalDetailKeepsItsBoundaryAndAppearsOnceBesideTheSheet(UnitSystem system) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        LengthUnit length = LengthUnit.FromKnownUnitSystem(system);
        double millimeters = LengthUnit.Scale(in length, in LengthUnit.Millimeters);
        await RhinoHost.RunAsync((
            from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, length, scale: false))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d / millimeters, 210d / millimeters, setActive: true)), static held => held.Close())
            from top in IO.lift(() => page.AddDetailView("Top", new Point2d(15, 15) / millimeters, new Point2d(120, 180) / millimeters, DefinedViewportProjection.Top))
            let center = new Point3d(200d, 95d, 0d) / millimeters
            let horizontal = 60d / millimeters
            let vertical = 75d / millimeters
            from outline in use(() => Assert.IsType<NurbsCurve>(new Ellipse(new Plane(center, Vector3d.XAxis, Vector3d.YAxis), horizontal, vertical).ToNurbsCurve()))
            from detail in Details.Add(page, "Side", outline, DefinedViewportProjection.Right)
            let side = Assert.IsType<DetailViewObject>(doc.Objects.FindId(detail))
            let sheet = page.MainViewport.Id
            let first = top.Viewport.Id
            let second = side.Viewport.Id
            from activated in IO.lift(() => {
                Assert.True(page.SetActiveDetail(side.Id));
                Assert.Equal(second, page.ActiveViewport.Id);
                using NurbsCurve stored = Assert.IsType<NurbsCurve>(side.DetailGeometry.Boundary);
                Assert.True(stored.TryGetEllipse(out _, RhinoMath.SqrtEpsilon));
                BoundingBox bounds = stored.GetBoundingBox(accurate: true);
                RhinoHost.PointsClose(center - new Vector3d(horizontal, vertical, 0d), bounds.Min / millimeters, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(center + new Vector3d(horizontal, vertical, 0d), bounds.Max / millimeters, RhinoMath.SqrtEpsilon);
            })
            from all in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: true))
            from pages in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: false))
            from observed in IO.lift(() => {
                Assert.Equal(sheet, Assert.Single(pages).Viewport.Id);
                Assert.Equal(sheet, all[0].Viewport.Id);
                Assert.Equivalent(new[] { first, second }, all.Tail.Map(static row => row.Viewport.Id).ToArray(), strict: true);
            })
            select unit).Bracket().OnMainThread);
    }

    // --- [FOCUS]

    [Fact]
    public async Task AFocusedDetailActivatesItsPageAndTheHoldReturnsThePriorFocus() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Preference<ViewportFocus> focus = Viewports.Focus(doc);
        await RhinoHost.RunAsync((
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d, 210d, setActive: false)), static held => held.Close())
            from detail in IO.lift(() => Assert.IsType<DetailViewObject>(page.AddDetailView("Top", new Point2d(20, 20), new Point2d(120, 120), DefinedViewportProjection.Top)))
            let wanted = new ViewportFocus.Detail(page.MainViewport.Id, detail.Id)
            let port = detail.DetailGeometry.Viewport.Id
            from byObject in Viewports.With(doc, new ViewportTarget.Id(detail.Id), static row => IO.lift(() => (row.Viewport.Id, row.Focus)))
            from byPort in Viewports.With(doc, new ViewportTarget.Id(port), static row => IO.lift(() => (row.Viewport.Id, row.Focus)))
            from before in focus.Read
            from during in (focus.Held(wanted) >> focus.Read.Map(read => (Focus: read, Active: Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewportID)))).Bracket()
            from after in focus.Read
            from observed in IO.lift(() => {
                Assert.Equal(port, byObject.Id);
                Assert.Equal(wanted, byObject.Focus);
                Assert.Equal(byObject, byPort);
                Assert.Equal(wanted, during.Focus);
                Assert.Equal(Some(port), during.Active);
                Assert.Equal(before, after);
                Assert.NotEqual(wanted, after);
            })
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public async Task AModelFocusOnAPageIsRefusedWithoutMovingTheActiveView() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Preference<ViewportFocus> focus = Viewports.Focus(doc);
        (ViewportFocus initial, ViewportFocus final) = await RhinoHost.RunAsync((
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d, 210d, setActive: false)), static held => held.Close())
            from before in focus.Read
            from refused in IO.liftVAsync(env => focus.Write(new ViewportFocus.Model(page.MainViewport.Id)).RunSafeAsync(env))
            from refusal in IO.lift(() => Expect.FailedReason(refused, RhinoReason.Mismatched))
            from after in focus.Read
            select (before, after)).Bracket().OnMainThread);
        Assert.Equal(initial, final);
    }
}
