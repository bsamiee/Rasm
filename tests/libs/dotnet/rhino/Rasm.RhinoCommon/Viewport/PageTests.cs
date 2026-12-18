using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PageTests(Fixtures fixtures) {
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

    [Fact]
    public async Task AnActiveEllipticalDetailKeepsItsBoundaryAndAppearsOnceBesideTheSheet() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d, 210d, setActive: true)), static held => held.Close())
            from top in IO.lift(() => page.AddDetailView("Top", new Point2d(15, 15), new Point2d(120, 180), DefinedViewportProjection.Top))
            let center = new Point3d(200d, 95d, 0d)
            let horizontal = 60d
            let vertical = 75d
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
                RhinoHost.PointsClose(center - new Vector3d(horizontal, vertical, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(center + new Vector3d(horizontal, vertical, 0d), bounds.Max, RhinoMath.SqrtEpsilon);
            })
            from all in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: true))
            from pages in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: false))
            from observed in IO.lift(() => {
                Assert.Equal(sheet, Assert.Single(pages).Viewport.Id);
                Assert.Equal(sheet, all[0].Viewport.Id);
                Assert.Equivalent(new[] { first, second }, all.Tail.Map(static row => row.Viewport.Id).ToArray(), strict: true);
            })
            select unit).OnMainThread);
    }
}
