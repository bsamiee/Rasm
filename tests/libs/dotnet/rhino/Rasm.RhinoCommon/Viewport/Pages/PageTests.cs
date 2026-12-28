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
    private static IO<RhinoPageView> Page(RhinoDoc doc, double width, double height, bool active = true)
        => from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false))
           from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), width, height, setActive: active)), static held => held.Close())
           select page;

    private static DetailViewObject Detail(RhinoDoc doc, Guid id) => Assert.IsType<DetailViewObject>(doc.Objects.FindId(id));

    // --- [LAYOUTS]

    [Fact]
    public async Task ASheetRefusedWithItsEditLeavesNoPageOrBlockAndGivesAnExistingPageItsSizeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Fin<Unit> refused, string[] pages, double width, int blocks) = await RhinoHost.RunAsync((
            from page in Page(doc, 297d, 210d, active: false)
            from frame in IO.lift(() => new FrameStyle(doc.Layers.CurrentLayer.Id, doc.DimStyles.Current.Id))
            from outcome in Commits.Commit(doc, "Outer", Seq(nameof(PageTests), "Added").IterM(name =>
                    IO.lift(LayoutName.Validated(name)).Bind(valid => Layouts.Ensure(doc, new LayoutSource.Created(
                        new LayoutSheet(valid, new Sheet(SheetSize.Standard.A3, SheetOrientation.Landscape), None, Some(frame), None)))).Map(static _ => unit))
                >> IO.lift(() => doc.InstanceDefinitions.ActiveCount).Bind(static framed => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, framed)))).Try().Run().As()
            select (outcome, doc.Views.GetPageViews().Select(static view => view.PageName).ToArray(), page.PageWidth, doc.InstanceDefinitions.ActiveCount))
            .Bracket().OnMainThread);

        Assert.Equal(1, Expect.FailedReason(refused, RhinoReason.Declined).Subject);
        Assert.Equal([nameof(PageTests)], pages);
        Assert.Equal(297d, width, 1e-9);
        Assert.Equal(0, blocks);
    }

    // --- [DETAILS]

    [Fact]
    public async Task AnArrangementMovesItsDetailOnTheSheetAndNothingWhenItNamesOneTwiceOrOneThatIsGone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid detail = await RhinoHost.RunAsync(IO.lift(() => {
            Assert.True(doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false));
            return doc.Views.AddPageView(nameof(PageTests), 297, 210, setActive: true)
                .AddDetailView("Front", new Point2d(30, 20), new Point2d(100, 100), DefinedViewportProjection.Front).Id;
        }).OnMainThread);
        IO<Point3d> corner = IO.lift(() => Detail(doc, detail).Geometry.GetBoundingBox(accurate: true).Min).OnMainThread;

        await Expect.FailReasonAsync(Aligned(detail, detail), RhinoReason.Repeated);
        await Expect.FailReasonAsync(Aligned(detail, Guid.NewGuid()), RhinoReason.Missing);
        RhinoHost.PointsClose(new Point3d(30, 20, 0), await RhinoHost.RunAsync(corner), 1e-6);
        await RhinoHost.RunAsync(Aligned(detail));
        RhinoHost.PointsClose(new Point3d(227, 20, 0), await RhinoHost.RunAsync(corner), 1e-6);

        IO<Seq<Guid>> Aligned(params Seq<Guid> details)
            => Details.Arrange(doc, new BoundingBox(0, 0, 0, 297, 210, 0), new FrameArrangement.Align(details, PaperAxis.Horizontal, FrameAlignment.End));
    }

    [Fact]
    public async Task AnActiveEllipticalDetailOnASheetInFeetKeepsItsFrameAndIsListedOnceBesideTheSheet() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        LengthUnit feet = LengthUnit.FromKnownUnitSystem(UnitSystem.Feet);
        await RhinoHost.RunAsync((
            from adjusted in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: false, feet, scale: false))
            from page in use(IO.lift(() => doc.Views.AddPageView(nameof(PageTests), 1d, 0.7d, setActive: true)), static held => held.Close())
            from top in Details.Add(page, "Top", new BoundingBox(0.05, 0.05, 0, 0.4, 0.6, 0), DefinedViewportProjection.Top)
            from outline in use(static () => Assert.IsType<NurbsCurve>(new Ellipse(new Plane(new Point3d(0.7, 0.3, 0), Vector3d.XAxis, Vector3d.YAxis), 0.2, 0.25).ToNurbsCurve()))
            from side in Details.Add(page, "Side", outline, DefinedViewportProjection.Right)
            from activated in Calls.Accepted(() => page.SetActiveDetail(side))
            from all in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: true))
            from pages in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: false))
            from observed in IO.lift(() => {
                using NurbsCurve stored = Assert.IsType<NurbsCurve>(Detail(doc, side).DetailGeometry.Boundary);
                Assert.True(stored.TryGetEllipse(out _, RhinoMath.SqrtEpsilon));
                BoundingBox millimeters = stored.GetBoundingBox(accurate: true);
                RhinoHost.PointsClose(new Point3d(152.4, 15.24, 0), millimeters.Min, 1e-6);
                RhinoHost.PointsClose(new Point3d(274.32, 167.64, 0), millimeters.Max, 1e-6);

                Guid sheet = page.MainViewport.Id;
                Assert.Equal(sheet, Assert.Single(pages).Viewport.Id);
                Assert.Equal(sheet, all[0].Viewport.Id);
                Assert.Equivalent(new[] { Detail(doc, top).Viewport.Id, Detail(doc, side).Viewport.Id }, all.Tail.Map(static row => row.Viewport.Id).ToArray(), strict: true);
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
            from page in Page(doc, 594d, 420d)
            from layer in IO.lift(() => doc.Layers[doc.Layers.Add("Joints", Color.Black)].Id)
            from wall in Details.Add(page, "Elevation", new BoundingBox(20, 20, 0, 270, 400, 0), DefinedViewportProjection.Front,
                new DetailState(Scale: twentieth, Layers: HashMap((layer, fine))))
            from closer in Details.Add(page, "Sill", new BoundingBox(290, 20, 0, 540, 400, 0), DefinedViewportProjection.Front,
                new DetailState(Scale: fifth, ProjectionLocked: false))
            from read in Details.Read(new DetailSource.Page(page)).Map(static rows => toHashMap(rows.Map(static row => (row.Id, row.State with { Name = None, Active = None }))))
            select (layer, read[wall], read[closer])).Bracket().OnMainThread);

        Assert.Equal(new DetailState(Scale: twentieth, ProjectionLocked: true, Layers: HashMap((joints, fine))), elevation);
        Assert.Equal(new DetailState(Scale: fifth, ProjectionLocked: false, Layers: HashMap<Guid, LayerViewportOverride>()), sill);
    }

    [Fact]
    public async Task ARefusedEditGivesADetailItsScaleAndFrameBackWithoutTakingItOffTheSheet() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DrawingScale twentieth = DrawingScale.FromTerms(1, 20).ThrowIfFail();
        DrawingScale fifth = DrawingScale.FromTerms(1, 5).ThrowIfFail();
        Error refusal = Error.New(nameof(ARefusedEditGivesADetailItsScaleAndFrameBackWithoutTakingItOffTheSheet));
        Atom<int> returned = Atom(0);
        (Fin<Unit> outcome, DetailState state, double width) = await RhinoHost.RunAsync((
            from page in Page(doc, 594d, 420d)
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

    private static PagePrint Halved(PrintPaper paper)
        => PagePrint.Validated((UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(100)), paper, DrawingScale.FromTerms(1, 2).ThrowIfFail(), density: 254d).ThrowIfFail();

    private static IO<Seq<(int Start, int Width)>> Inked(RhinoDoc doc, RhinoPageView page, PagePrint print, bool down)
        => Captures.Each(doc, new PictureSource.Printed(new PageSource.Sheet(new ViewportTarget.Id(page.MainViewport.Id), print)), (bitmap, _) =>
            IO.lift(() => toSeq(Range(0, down ? bitmap.Height : bitmap.Width)).Fold(Seq<(int Start, int Width)>(), (runs, at) => {
                Color pixel = down ? bitmap.GetPixel(bitmap.Width / 2, at) : bitmap.GetPixel(at, bitmap.Height / 2);
                return pixel.A <= 127 || pixel.GetBrightness() >= 0.5f ? runs
                    : runs is [.., var last] && last.Start + last.Width == at ? runs.Init.Add((last.Start, last.Width + 1)) : runs.Add((at, 1));
            }).Strict())).Map(static rows => Assert.Single(rows));

    [Fact]
    public async Task AHalfSizePrintMeasuresHalfThePageAndDrawsItsLinesHalfAsWide() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PagePrint print = Halved(new PrintPaper(UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(60)) {
            Margins = PrinterMargins.None with { Left = UnitsNet.Length.FromMillimeters(5) },
        });
        Seq<(int Start, int Width)> inked = await RhinoHost.RunAsync((
            from page in Page(doc, 200d, 100d)
            from drawn in Seq(40d, 160d).MapM(x => Calls.Accepted(() => doc.Objects.AddLine(new Point3d(x, 10, 0), new Point3d(x, 90, 0), new ObjectAttributes {
                Space = ActiveSpace.PageSpace, ViewportId = page.MainViewport.Id, ColorSource = ObjectColorSource.ColorFromObject, ObjectColor = Color.Black,
                PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromObject, PlotWeight = 1d,
            }) != Guid.Empty))
            from runs in Inked(doc, page, print, down: false)
            select runs).Bracket().OnMainThread);

        Assert.Equal(2, inked.Count);
        Assert.All(inked, static run => Assert.InRange(run.Width, 4, 6));
        Assert.All(inked.Zip(Seq(200d, 800d)), static line => Assert.Equal(line.Second, line.First.Start + (line.First.Width - 1) / 2d, 1.5d));
    }

    [Fact]
    public async Task ASectionHatchIsHalfAsWideOnAHalfSizePrintAndItsObjectKeepsItsStyle() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PagePrint print = Halved(new PrintPaper(UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(50)));
        (Seq<(int Start, int Width)> inked, Seq<PrintDeviation> deviations, bool kept) = await RhinoHost.RunAsync((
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
            from page in Page(doc, 200d, 100d)
            from detail in Details.Add(page, "Plan", new BoundingBox(10, 10, 0, 190, 90, 0), DefinedViewportProjection.Top, new DetailState(Scale: DrawingScale.Full),
                new CameraFit.Extents(new BoundingBox(-50d, -30d, 0d, 50d, 30d, 20d)))
            from cut in ClippingPlanes.Add(doc, new Plane(new Point3d(-60d, 40d, 10d), Vector3d.XAxis, -Vector3d.YAxis),
                [ClippingPlanes.SetExtents(new Interval(0d, 120d), new Interval(0d, 80d)), ClippingPlanes.Viewports([Detail(doc, detail).DetailGeometry.Viewport.Id])])
            from found in print.Preflight(page)
            from runs in Inked(doc, page, print, down: true)
            select (runs, found, Assert.IsType<BrepObject>(doc.Objects.FindId(id)).Attributes.SectionStyleIndex == index)).Bracket().OnMainThread);

        Assert.Empty(deviations);
        Assert.True(kept);
        Assert.InRange(inked.Count, 2, 3);
        Assert.All(inked, static run => Assert.InRange(run.Width, 4, 6));
        Assert.All(inked.Zip(inked.Tail), static pair => Assert.InRange(pair.Second.Start - pair.First.Start, 99, 101));
    }

    // --- [FOCUS]

    [Fact]
    public async Task AFocusedDetailActivatesItsPageUntilTheHoldEndsAndAModelFocusOnThatPageMovesNothing() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Preference<ViewportFocus> focus = Viewports.Focus(doc);
        IO<(ViewportFocus Focus, Option<Guid> Active)> shown = focus.Read.Map(read => (read, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewportID)));
        await RhinoHost.RunAsync((
            from page in Page(doc, 297d, 210d, active: false)
            from detail in Details.Add(page, "Top", new BoundingBox(20, 20, 0, 120, 120, 0), DefinedViewportProjection.Top)
            let port = Detail(doc, detail).DetailGeometry.Viewport.Id
            let wanted = new ViewportFocus(page.MainViewport.Id, Space.Page, detail)
            from found in Seq(detail, port).MapM(id => Viewports.With(doc, new ViewportTarget.Id(id), static row => IO.lift(() => (row.Viewport.Id, row.Focus))))
            from before in shown
            from refused in IO.liftVAsync(env => focus.Write(new ViewportFocus(page.MainViewport.Id, Space.Model)).RunSafeAsync(env))
            from unmoved in shown
            from during in (focus.Held(wanted) >> shown).Bracket()
            from after in shown
            from observed in IO.lift(() => {
                Assert.Equal([(port, wanted), (port, wanted)], found);
                Expect.FailedReason(refused, RhinoReason.Mismatched);
                Assert.Equal((wanted, Some(port)), during);
                Assert.Equal((before, before), (unmoved, after));
                Assert.NotEqual(wanted, after.Focus);
            })
            select unit).Bracket().OnMainThread);
    }
}
