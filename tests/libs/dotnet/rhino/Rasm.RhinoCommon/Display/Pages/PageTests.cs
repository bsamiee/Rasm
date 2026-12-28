using System.Drawing;
using Rasm.Drafting;
using Rasm.Drafting.Naming;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Display.Tests.Pages;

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
            from frame in IO.lift(() => new MarkStyle(doc.Layers.CurrentLayer.Id, doc.DimStyles.Current.Id))
            from outcome in Commits.Commit(doc, "Outer", Seq(nameof(PageTests), "Added").IterM(name =>
                    IO.lift(LayoutName.Validated(name)).Bind(valid => Layouts.Ensure(doc, new LayoutSource.Created(
                        new LayoutSheet(valid, new Sheet(SheetSize.A3, SheetOrientation.Landscape), None, Some(frame), None)))).Map(static _ => unit))
                >> IO.lift(() => doc.InstanceDefinitions.ActiveCount).Bind(static framed => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, framed)))).Try().Run().As()
            select (outcome, doc.Views.GetPageViews().Select(static view => view.PageName).ToArray(), page.PageWidth, doc.InstanceDefinitions.ActiveCount))
            .Bracket().OnMainThread);

        Assert.Equal(1, Expect.FailedReason(refused, RhinoReason.Declined).Subject);
        Assert.Equal([nameof(PageTests)], pages);
        Assert.Equal(297d, width, 1e-9);
        Assert.Equal(0, blocks);
    }

    [Fact]
    public async Task ATitleWrittenAfterItsBlockWasDrawnShowsInTheBlock() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Sheet sheet = new(SheetSize.A3, SheetOrientation.Landscape);
        SheetNumbers numbers = new(NamingStandard.Ncs, HashMap<TitleField, TitleSource>((TitleField.Title, new TitleSource.LayoutText("title"))));
        TitleBlock block = TitleBlock.Validated([TitleField.Title], RevisionScheme.Iso7200, HashMap((TitleField.Title, "Plan"))).ThrowIfFail();
        IO<string> shown =
            from placed in IO.lift(() => Assert.Single(doc.Objects.OfType<InstanceObject>()))
            let member = Assert.Single(placed.InstanceDefinition.GetObjects().OfType<TextObject>())
            from text in FieldText.Format(doc, member.AnnotationGeometry.PlainTextWithFields, member, placed, placed)
            select text;
        (string first, string second) = await RhinoHost.RunAsync((
            from page in Page(doc, 420d, 297d)
            from drawn in numbers.Draw(doc, page, sheet, block, new MarkStyle(doc.Layers.CurrentLayer.Id, doc.DimStyles.Current.Id))
            from before in shown
            from titled in numbers.Title(doc, page, sheet.Convention, HashMap((TitleField.Title, "Section")))
            from after in shown
            select (before, after)).Bracket().OnMainThread);

        Assert.Equal(("Plan", "Section"), (first, second));
    }

    // --- [DETAILS]

    [Fact]
    public async Task ARepeatedOrMissingDetailRefusesTheArrangementBeforeTheFirstMove() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid detail = await RhinoHost.RunAsync(IO.lift(() => {
            Assert.True(doc.AdjustLengthUnits(modelUnits: false, LengthUnit.Millimeters, scale: false));
            RhinoPageView page = Assert.IsType<RhinoPageView>(doc.Views.AddPageView(nameof(PageTests), 297, 210, setActive: true));
            return Assert.IsType<DetailViewObject>(page.AddDetailView("Front", new Point2d(30, 20), new Point2d(100, 100), DefinedViewportProjection.Front)).Id;
        }).OnMainThread);
        IO<BoundingBox> bounds = IO.lift(() => Detail(doc, detail).Geometry.GetBoundingBox(accurate: true)).OnMainThread;
        BoundingBox original = await RhinoHost.RunAsync(bounds);

        await Expect.FailReasonAsync(Aligned(detail, detail), RhinoReason.Repeated);
        await Expect.FailReasonAsync(Aligned(detail, Guid.NewGuid()), RhinoReason.Missing);
        Assert.Equal(original, await RhinoHost.RunAsync(bounds));
        await RhinoHost.RunAsync(Aligned(detail));
        RhinoHost.PointsClose(new Point3d(0, 20, 0), (await RhinoHost.RunAsync(bounds)).Min, 1e-6);

        IO<Seq<Guid>> Aligned(params Seq<Guid> details)
            => Details.Arrange(doc, new BoundingBox(0, 0, 0, 297, 210, 0), new FrameArrangement.Align(details, PhysicalAxis.Horizontal, FrameAlignment.Start));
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
            from top in IO.lift(() => Assert.IsType<DetailViewObject>(
                page.AddDetailView("Top", new Point2d(15, 15) / millimeters, new Point2d(120, 180) / millimeters, DefinedViewportProjection.Top)))
            let center = new Point3d(200d, 95d, 0d) / millimeters
            let horizontal = 60d / millimeters
            let vertical = 75d / millimeters
            from outline in use(() => Assert.IsType<NurbsCurve>(new Ellipse(new Plane(center, Vector3d.XAxis, Vector3d.YAxis), horizontal, vertical).ToNurbsCurve()))
            from side in Details.Add(page, "Side", outline, DefinedViewportProjection.Right).Map(id => Detail(doc, id))
            let sheet = page.MainViewport.Id
            from activated in IO.lift(() => {
                Assert.True(page.SetActiveDetail(side.Id));
                Assert.Equal(side.Viewport.Id, page.ActiveViewport.Id);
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
                Assert.Equivalent(new[] { top.Viewport.Id, side.Viewport.Id }, all.Tail.Map(static row => row.Viewport.Id).ToArray(), strict: true);
            })
            select unit).Bracket().OnMainThread);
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
        Assert.Equal((Some(twentieth), Some(value: true)), (state.Scale, state.ProjectionLocked));
        Assert.Equal(250d, width, RhinoMath.SqrtEpsilon);
        Assert.Equal(0, returned.Value);
    }

    // --- [PRINTS]

    private static PagePrint Halved(PrintPaper paper)
        => PagePrint.Validated(paper, density: 254d, DrawingScale.FromTerms(1, 2).ThrowIfFail(), (UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(100))).ThrowIfFail();

    private static IO<Seq<(int Start, int Width)>> Inked(RhinoDoc doc, RhinoPageView page, PagePrint print, bool down)
        => Captures.Each(doc, new PageCapture(ViewportTarget.Of(page), print), (bitmap, _) =>
            IO.lift(() => toSeq(Range(0, down ? bitmap.Height : bitmap.Width)).Fold(Seq<(int Start, int Width)>(), (runs, at) => {
                Color pixel = down ? bitmap.GetPixel(bitmap.Width / 2, at) : bitmap.GetPixel(at, bitmap.Height / 2);
                return pixel.A <= 127 || pixel.GetBrightness() >= 0.5f ? runs
                    : runs is [.., var last] && last.Start + last.Width == at ? runs.Init.Add((last.Start, last.Width + 1)) : runs.Add((at, 1));
            }).Strict())).Map(static rows => Assert.Single(rows));

    [Fact]
    public async Task AHalfSizePrintMeasuresHalfThePageAndDrawsItsLinesHalfAsWide() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PagePrint print = Halved(new PrintPaper(UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(60)) {
            Printable = new SheetBounds(UnitsNet.Length.FromMillimeters(5), UnitsNet.Length.Zero, UnitsNet.Length.FromMillimeters(100), UnitsNet.Length.FromMillimeters(60)),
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
        (Seq<(int Start, int Width)> inked, PrintPreflight preflight, bool kept) = await RhinoHost.RunAsync((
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
                Some<CameraFit>(new CameraFit.Extents(new BoundingBox(-50d, -30d, 0d, 50d, 30d, 20d))))
            from cut in ClippingPlanes.Add(doc, new Plane(new Point3d(-60d, 40d, 10d), Vector3d.XAxis, -Vector3d.YAxis),
                [ClippingPlanes.SetExtents(new Interval(0d, 120d), new Interval(0d, 80d)), ClippingPlanes.Viewports([Detail(doc, detail).DetailGeometry.Viewport.Id])])
            from found in print.Preflight(page)
            from runs in Inked(doc, page, print, down: true)
            select (runs, found, Assert.IsType<BrepObject>(doc.Objects.FindId(id)).Attributes.SectionStyleIndex == index)).Bracket().OnMainThread);

        Assert.True(preflight.IsTrue, preflight.ToString());
        Assert.True(kept);
        Assert.InRange(inked.Count, 2, 3);
        Assert.All(inked, static run => Assert.InRange(run.Width, 4, 6));
        Assert.All(inked.Zip(inked.Tail), static pair => Assert.InRange(pair.Second.Start - pair.First.Start, 99, 101));
    }

    // --- [FOCUS]

    [Fact]
    public async Task AFocusedDetailActivatesItsPageUntilTheHoldEnds() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Preference<ViewportTarget> focus = Viewports.Focus(doc);
        IO<(ViewportTarget Focus, Option<Guid> Active)> shown = focus.Read.Map(read => (read, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewportID)));
        await RhinoHost.RunAsync((
            from page in Page(doc, 297d, 210d, active: false)
            from detail in Details.Add(page, "Top", new BoundingBox(20, 20, 0, 120, 120, 0), DefinedViewportProjection.Top)
            let port = Detail(doc, detail).DetailGeometry.Viewport.Id
            let wanted = (ViewportTarget)detail
            from found in Seq(detail, port).MapM(id => Viewports.With(doc, id, static row => IO.lift(() => (row.Viewport.Id, row.Target))))
            from before in shown
            from during in (focus.Held(wanted) >> shown).Bracket()
            from after in shown
            from observed in IO.lift(() => {
                Assert.Equal([(port, wanted), (port, wanted)], found);
                Assert.Equal((wanted, Some(port)), during);
                Assert.Equal(before, after);
                Assert.NotEqual(wanted, after.Focus);
            })
            select unit).Bracket().OnMainThread);
    }
}
