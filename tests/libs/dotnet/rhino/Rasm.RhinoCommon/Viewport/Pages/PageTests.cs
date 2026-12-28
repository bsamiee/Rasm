using System.Drawing;
using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport.Pages;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PageTests(Fixtures fixtures) {

    // --- [LAYOUTS]

    [Fact]
    public async Task ASheetRefusedWithItsEditLeavesNoPageOrBlockAndGivesAnExistingPageItsSizeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (int framed, Fin<Unit> refused, string[] pages, double width, int blocks) = await RhinoHost.RunAsync((
            from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 297d, 210d, setActive: false)), static held => held.Close())
            from frame in IO.lift(() => new FrameStyle(doc.Layers.CurrentLayer.Id, doc.DimStyles.Current.Id))
            from counted in IO.lift(static () => Atom(0))
            from outcome in Commits.Commit(doc, "Outer", Seq(nameof(PageTests), "Added").IterM(name =>
                    IO.lift(LayoutName.Validated(name)).Bind(valid => Layouts.Ensure(doc, new LayoutSource.Created(
                        new LayoutSheet(valid, new Sheet(SheetSize.Standard.A3, SheetOrientation.Landscape), None, Some(frame), None)))).Map(static _ => unit))
                >> IO.lift(() => ignore(counted.Swap(_ => doc.InstanceDefinitions.ActiveCount)))
                >> IO.fail<Unit>(Errors.Closed)).Try().Run().As()
            select (counted.Value, outcome, doc.Views.GetPageViews().Select(static view => view.PageName).ToArray(), page.PageWidth, doc.InstanceDefinitions.ActiveCount))
            .Bracket().OnMainThread);

        Assert.Equal(1, framed);
        Assert.Equal(Errors.Closed, refused.RequireFailure());
        Assert.Equal([nameof(PageTests)], pages);
        Assert.Equal(297d, width, 1e-9);
        Assert.Equal(0, blocks);
    }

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

    [Fact]
    public async Task ARefusedEditGivesADetailItsScaleAndFrameBackWithoutTakingItOffTheSheet() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DrawingScale twentieth = DrawingScale.FromTerms(1, 20).ThrowIfFail();
        DrawingScale fifth = DrawingScale.FromTerms(1, 5).ThrowIfFail();
        Error refusal = Error.New(nameof(ARefusedEditGivesADetailItsScaleAndFrameBackWithoutTakingItOffTheSheet));
        Atom<int> returned = Atom(0);
        (Fin<Unit> outcome, DetailState state, double width) = await RhinoHost.RunAsync((
            from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 594d, 420d, setActive: true)), static held => held.Close())
            from detail in Details.Add(page, "Elevation", new BoundingBox(20, 20, 0, 270, 400, 0), DefinedViewportProjection.Front, new DetailState(Scale: twentieth))
            from narrow in use(static () => new Rectangle3d(Plane.WorldXY, new Interval(20, 120), new Interval(20, 100)).ToNurbsCurve())
            from watched in DocumentEvents.ObjectUndeleted.In(doc).Subscribe(_ => returned.Swap(static count => count + 1))
            from refused in Commits.Commit(doc, "Sheet", Commits.Commit(doc, "Refused",
                from written in Details.Write(doc, detail, new DetailState(Scale: fifth), narrow)
                from failed in IO.fail<Unit>(refusal)
                select failed).Try().Run().As())
            from rows in Details.Read(new DetailSource.Page(page))
            let row = Assert.Single(rows)
            select (refused, row.State, row.Boundary.GetBoundingBox(accurate: true).Diagonal.X)).Bracket().OnMainThread);

        Assert.Same(refusal, outcome.RequireFailure());
        Assert.Equal((Some(twentieth), Some(true)), (state.Scale, state.ProjectionLocked));
        Assert.Equal(250d, width, RhinoMath.SqrtEpsilon);
        Assert.Equal(0, returned.Value);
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
            from rows in Captures.Each(doc, new PictureSource.Printed(new PageSource.Sheet(new ViewportTarget.Id(page.MainViewport.Id), print)),
                static (bitmap, _) => IO.lift(() => Enumerable.Range(0, bitmap.Width).Select(x => IsInk(bitmap.GetPixel(x, bitmap.Height / 2))).ToArray()))
            select Assert.Single(rows)).Bracket().OnMainThread);

        Assert.Equal(1000, inked.Length);
        int[] dots = [.. inked.Index().Where(static dot => dot.Item).Select(static dot => dot.Index)];
        Assert.All(Seq((Center: 200, Side: dots.Where(static at => at < 500)), (Center: 800, Side: dots.Where(static at => at >= 500))), static line => {
            Assert.InRange(line.Side.Count(), 4, 6);
            Assert.InRange(line.Side.Average(), line.Center - 1.5d, line.Center + 1.5d);
        });
    }

    [Fact]
    public async Task ASectionHatchIsHalfAsWideOnAHalfSizePrintAndItsObjectKeepsItsStyle() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PagePrint print = PagePrint.Validated((UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(100)),
            new PrintPaper(UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(50)), DrawingScale.FromTerms(1, 2).ThrowIfFail(), density: 254d).ThrowIfFail();
        (bool[] inked, Seq<PrintDeviation> deviations, bool kept) = await RhinoHost.RunAsync((
            from paper in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false))
            from model in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))
            from line in use(static () => new HatchLine { Offset = new Vector2d(0d, 20d) })
            from pattern in use(static () => new HatchPattern {
                Name = nameof(PageTests), FillType = HatchPatternFillType.Lines, PatternUnitSystem = UnitSystem.Millimeters, AlwaysModelDistances = true,
            })
            from lined in Calls.Accepted(() => pattern.SetHatchLines([line]) is 1)
            from style in use(() => new SectionStyle {
                Name = nameof(PageTests), HatchIndex = doc.HatchPatterns.Add(pattern), HatchPatternPlotWeightMillimeters = 1d, HatchPatternColor = Color.Black,
                HatchPatternPrintColor = Color.Black, BoundaryVisible = false, BackgroundFillMode = SectionBackgroundFillMode.None,
            })
            from wall in use(static () => new Box(Plane.WorldXY, new Interval(-50d, 50d), new Interval(-30d, 30d), new Interval(0d, 20d)).ToBrep())
            from index in IO.lift(() => doc.SectionStyles.Add(style))
            from id in IO.lift(() => doc.Objects.AddBrep(wall, new ObjectAttributes {
                ColorSource = ObjectColorSource.ColorFromObject, ObjectColor = Color.White, PlotColorSource = ObjectPlotColorSource.PlotColorFromObject, PlotColor = Color.White,
                SectionAttributesSource = ObjectSectionAttributesSource.FromObject, SectionStyleIndex = index,
            }))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 200d, 100d, setActive: true)), static held => held.Close())
            from detail in Details.Add(page, "Plan", new BoundingBox(10, 10, 0, 190, 90, 0), DefinedViewportProjection.Top, new DetailState(Scale: DrawingScale.Full),
                new CameraFit.Extents(new BoundingBox(-50d, -30d, 0d, 50d, 30d, 20d)))
            let viewport = Assert.IsType<DetailViewObject>(doc.Objects.FindId(detail)).DetailGeometry.Viewport.Id
            from cut in ClippingPlanes.Add(doc, new Plane(new Point3d(-60d, 40d, 10d), Vector3d.XAxis, -Vector3d.YAxis),
                [ClippingPlanes.SetExtents(new Interval(0d, 120d), new Interval(0d, 80d)), ClippingPlanes.Viewports([viewport])])
            from found in print.Preflight(page)
            from columns in Captures.Each(doc, new PictureSource.Printed(new PageSource.Sheet(new ViewportTarget.Id(page.MainViewport.Id), print)),
                static (bitmap, _) => IO.lift(() => Enumerable.Range(0, bitmap.Height).Select(y => IsInk(bitmap.GetPixel(bitmap.Width / 2, y))).ToArray()))
            select (Assert.Single(columns), found, Assert.IsType<BrepObject>(doc.Objects.FindId(id)).Attributes.SectionStyleIndex == index)).Bracket().OnMainThread);

        Assert.Empty(deviations);
        Assert.True(kept);
        int[] rises = [.. inked.Index().Where(row => row.Item && row.Index > 0 && !inked[row.Index - 1]).Select(static row => row.Index)];
        Assert.InRange(rises.Length, 2, 3);
        Assert.All(rises, start => Assert.InRange(inked.Skip(start).TakeWhile(static ink => ink).Count(), 4, 6));
        Assert.All(rises.Zip(rises.Skip(1)), static pair => Assert.InRange(pair.Second - pair.First, 99, 101));
    }

    private static bool IsInk(Color pixel) => pixel.A > 127 && pixel.GetBrightness() < 0.5f;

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
