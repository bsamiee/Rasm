using System.Drawing;
using Rasm.Drafting.Scales;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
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

    [Fact]
    public async Task ADetailAtAScaleLocksItsProjectionAndKeepsItsPensToItself() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DrawingScale twentieth = DrawingScale.FromTerms(1, 20).ThrowIfFail();
        DrawingScale fifth = DrawingScale.FromTerms(1, 5).ThrowIfFail();
        LayerViewportOverride fine = new(PlotWeight: PlotWeight.FromHost(0.13d));
        (Guid joints, DetailState elevation, DetailState sill) = await RhinoHost.RunAsync((
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 594d, 420d, setActive: true)), static held => held.Close())
            from layer in IO.lift(() => doc.Layers[doc.Layers.Add("Joints", Color.Black)].Id)
            from wall in Details.Add(page, "Elevation", new BoundingBox(20, 20, 0, 270, 400, 0), DefinedViewportProjection.Front,
                new DetailState(Scale: twentieth, Layers: HashMap((layer, fine))))
            from closer in Details.Add(page, "Sill", new BoundingBox(290, 20, 0, 540, 400, 0), DefinedViewportProjection.Front,
                new DetailState(Scale: fifth, ProjectionLocked: false))
            from read in Details.Read(new DetailSource.Page(page)).Map(static rows => toHashMap(rows.Map(static row => (row.Id, row.State))))
            select (layer, read[wall], read[closer])).Bracket().OnMainThread);

        Assert.Equal(Some(twentieth), elevation.Scale);
        Assert.Equal(Some(true), elevation.ProjectionLocked);
        Assert.Equal(Some(HashMap((joints, fine))), elevation.Layers);
        Assert.Equal(Some(fifth), sill.Scale);
        Assert.Equal(Some(false), sill.ProjectionLocked);
        Assert.Equal(Some(HashMap<Guid, LayerViewportOverride>()), sill.Layers);
    }

    // --- [PRINTS]

    [Fact]
    public async Task AHalfSizePrintMeasuresHalfThePageAndDrawsItsLinesHalfAsWide() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PrintPaper paper = new(UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(60)) {
            Margins = PrinterMargins.None with { Left = UnitsNet.Length.FromMillimeters(5) },
        };
        PagePrint print = PagePrint.Validated((UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(100)), paper,
            DrawingScale.FromTerms(1, 2).ThrowIfFail(), density: 254d).ThrowIfFail();
        bool[] inked = await RhinoHost.RunAsync((
            from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 200d, 100d, setActive: true)), static held => held.Close())
            from drawn in Seq(40d, 160d).MapM(x => Calls.Accepted(() => doc.Objects.AddLine(new Point3d(x, 10, 0), new Point3d(x, 90, 0), new ObjectAttributes {
                Space = ActiveSpace.PageSpace, ViewportId = page.MainViewport.Id, ColorSource = ObjectColorSource.ColorFromObject, ObjectColor = Color.Black,
                PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromObject, PlotWeight = 1d,
            }) != Guid.Empty))
            from rows in Captures.Each(doc, new PictureSource.Printed(new PageSource.Views(
                    new ViewportTarget.Id(page.MainViewport.Id), print.Request)),
                static (bitmap, _) => IO.lift(() => Enumerable.Range(0, bitmap.Width)
                    .Select(x => bitmap.GetPixel(x, bitmap.Height / 2) is { A: > 127 } pixel && pixel.GetBrightness() < 0.5f).ToArray()))
            select Assert.Single(rows)).Bracket().OnMainThread);

        Assert.Equal(1000, inked.Length);
        int[] dots = [.. inked.Index().Where(static dot => dot.Item).Select(static dot => dot.Index)];
        Assert.All(Seq((Center: 200, Side: dots.Where(static at => at < 500)), (Center: 800, Side: dots.Where(static at => at >= 500))), static line => {
            Assert.InRange(line.Side.Count(), 4, 6);
            Assert.InRange(line.Side.Average(), line.Center - 1.5d, line.Center + 1.5d);
        });
    }

    // --- [FOCUS]

    [Fact]
    public async Task AFocusedDetailActivatesItsPageAndTheHoldReturnsThePriorFocus() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Preference<ViewportFocus> focus = Viewports.Focus(doc);
        await RhinoHost.RunAsync((
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d, 210d, setActive: false)), static held => held.Close())
            from detail in IO.lift(() => Assert.IsType<DetailViewObject>(page.AddDetailView("Top", new Point2d(20, 20), new Point2d(120, 120), DefinedViewportProjection.Top)))
            let wanted = new ViewportFocus(page.MainViewport.Id, Space.Page, detail.Id)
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
            from refused in IO.liftVAsync(env => focus.Write(new ViewportFocus(page.MainViewport.Id, Space.Model)).RunSafeAsync(env))
            from refusal in IO.lift(() => Expect.FailedReason(refused, RhinoReason.Mismatched))
            from after in focus.Read
            select (before, after)).Bracket().OnMainThread);
        Assert.Equal(initial, final);
    }
}
