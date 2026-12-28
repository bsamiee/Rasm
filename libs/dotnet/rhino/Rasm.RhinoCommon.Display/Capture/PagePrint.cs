using System.ComponentModel;
using System.Drawing;
using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A paper as a printer takes it: its size, the part the printer reaches, and how much longer than stated it draws")]
public sealed record PrintPaper {
    public PrintPaper(UnitsNet.Length width, UnitsNet.Length height)
        => (Width, Height, Printable) = (width, height, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, width, height));

    public UnitsNet.Length Width { get; }
    public UnitsNet.Length Height { get; }

    [Description("The printer's own name for the paper")]
    public Option<string> Form { get; init; }

    public SheetBounds Printable { get; init; }

    [Description("What a ruler finds on a print over what was stated, 1.002 where a meter comes out 2 mm too long. The print is corrected by it")]
    public (double Across, double Up) Stretch { get; init; } = (1d, 1d);

    public static PrintPaper Of(Sheet sheet) => new(sheet.Extent.Width, sheet.Extent.Height);
}

[Description("What of a layout a print can't draw true")]
public sealed record PrintPreflight(
    [property: Description("Objects and details the printer cuts off")] Seq<Guid> Cropped,
    [property: Description("Details without a scale")] Seq<Guid> Unscaled,
    [property: Description("Details where a dot covers more of the model than asked for")] Seq<(Guid Detail, UnitsNet.Length Dot)> Coarse,
    [property: Description("Hatches that follow the paper, and so measure true at one scale only")] Seq<(Guid Detail, DetailHatch Hatch)> PaperHatches,
    [property: Description("Objects whose section hatch keeps its pen on a reduced print")] Seq<Guid> SectionPens) {
    [Description("The printer draws the layout as a picture underneath the marks")]
    public bool Rasterized { get; init; }

    public bool IsTrue => !Rasterized && Cropped.IsEmpty && Unscaled.IsEmpty && Coarse.IsEmpty && PaperHatches.IsEmpty && SectionPens.IsEmpty;
}

[Description("One sheet from a printer or in a file: its paper, the dots of an inch, and the scale of what is on it")]
public sealed record PagePrint {
    internal const double PointsPerInch = 72d;

    private PagePrint(PrintPaper paper, double density, Size media) => (Paper, Density, Media) = (paper, density, media);

    public PrintPaper Paper { get; }
    public double Density { get; }
    public Size Media { get; }

    [Description("Without one a layout keeps its size, and a view is fitted on the paper")]
    public Option<DrawingScale> Scale { get; init; }

    [Description("Size of the page laid in the middle of the paper, the paper's own without one. A layout of another size is refused")]
    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Page { get; internal init; }

    public static Fin<PagePrint> Validated(
        PrintPaper paper, double density, Option<DrawingScale> scale = default, Option<(UnitsNet.Length Width, UnitsNet.Length Height)> page = default)
        => from sized in Fault.Unless(page.ForAll(static size => size.Width > UnitsNet.Length.Zero && size.Height > UnitsNet.Length.Zero)
               && paper.Stretch is { Across: > 0d and < double.PositiveInfinity, Up: > 0d and < double.PositiveInfinity }, RhinoReason.OutOfRange, (page, paper))
           let reached = paper.Printable
           from printable in Fault.Unless(reached.Left >= UnitsNet.Length.Zero && reached.Bottom >= UnitsNet.Length.Zero && reached.Right <= paper.Width && reached.Top <= paper.Height
               && reached.Width > UnitsNet.Length.Zero && reached.Height > UnitsNet.Length.Zero, RhinoReason.OutOfRange, paper)
           from media in Pixels(paper.Width.Inches.ToDouble(), paper.Height.Inches.ToDouble(), density, MidpointRounding.ToEven)
           select new PagePrint(paper, density, media) { Scale = scale, Page = page };

    [Description("The largest scale that keeps an area of a page, then the smallest paper, turned as the page is")]
    public static Option<PagePrint> Fitted(
        (UnitsNet.Length Width, UnitsNet.Length Height) page, SheetBounds area, Seq<PrintPaper> papers, ScaleSeries series, double density)
        => toSeq(papers.Choose(paper => Validated(paper, density, page: page).ToOption())
            .Choose(print => toSeq(series.Members.OrderDescending()).Map(scale => print with { Scale = scale }).Find(scaled => scaled.Keeps(area)))
            .OrderByDescending(static print => print.Reduced).ThenBy(static print => print.Paper.Width * print.Paper.Height)
            .ThenByDescending(print => print.Paper.Width > print.Paper.Height == page.Width > page.Height)).Head;

    [Description("Pixels a rectangle takes at a density, both in one unit of length")]
    public static Fin<Size> Pixels(double width, double height, double density, MidpointRounding rounding) {
        (double across, double down) = (double.Round(width * density, rounding), double.Round(height * density, rounding));
        return Fault.Unless(density is > 0d and < double.PositiveInfinity && across is > 0d and <= int.MaxValue && down is > 0d and <= int.MaxValue,
            RhinoReason.OutOfRange, (width, height, density)).Map(_ => new Size(int.CreateChecked(across), int.CreateChecked(down)));
    }

    // --- [PLACES]

    internal DrawingScale Reduced => Scale.IfNone(DrawingScale.Full);

    private (UnitsNet.Length X, UnitsNet.Length Y) Corner
        => Page.Map(page => ((Paper.Width - Reduced.ToPaper(page.Width)) / 2, (Paper.Height - Reduced.ToPaper(page.Height)) / 2)).IfNone((UnitsNet.Length.Zero, UnitsNet.Length.Zero));

    [Description("Where the page lies on the paper")]
    public SheetBounds Extent
        => Page.Map(page => OnPaper(new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, page.Width, page.Height)))
            .IfNone(() => new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Paper.Width, Paper.Height));

    [Description("Where an area of the page lies on the paper, at the size it is printed")]
    public SheetBounds OnPaper(SheetBounds area) {
        (UnitsNet.Length x, UnitsNet.Length y) = Corner;
        return new(x + Reduced.ToPaper(area.Left), y + Reduced.ToPaper(area.Bottom), x + Reduced.ToPaper(area.Right), y + Reduced.ToPaper(area.Top));
    }

    private (UnitsNet.Length X, UnitsNet.Length Y) Inked((UnitsNet.Length X, UnitsNet.Length Y) place) {
        ((UnitsNet.Length x, UnitsNet.Length y), (UnitsNet.Length across, UnitsNet.Length up)) = (Corner, Paper.Printable.Center);
        return (across + (x + Reduced.ToPaper(place.X) - across) / Paper.Stretch.Across, up + (y + Reduced.ToPaper(place.Y) - up) / Paper.Stretch.Up);
    }

    [Description("Whether the printer reaches all of an area of the page, to half a dot")]
    public bool Keeps(SheetBounds area) {
        ((UnitsNet.Length left, UnitsNet.Length bottom), (UnitsNet.Length right, UnitsNet.Length top)) = (Inked((area.Left, area.Bottom)), Inked((area.Right, area.Top)));
        SheetBounds reached = Paper.Printable.Inset(UnitsNet.Length.FromInches(-0.5d / Density));
        return left >= reached.Left && bottom >= reached.Bottom && right <= reached.Right && top <= reached.Top;
    }

    [Description("How much of the model one dot covers in a detail, or in a view at this scale")]
    public UnitsNet.Length Dot(DrawingScale detail) => detail.Compose(Reduced).ToModel(UnitsNet.Length.FromInches(1d / Density));

    internal PointF At((UnitsNet.Length X, UnitsNet.Length Y) place, double perInch) {
        (UnitsNet.Length x, UnitsNet.Length y) = Inked(place);
        return new((float)(x.Inches.ToDouble() * perInch), (float)((Paper.Height - y).Inches.ToDouble() * perInch));
    }

    internal float Across(UnitsNet.Length length, double perInch) => (float)(Reduced.ToPaper(length).Inches.ToDouble() * perInch / Paper.Stretch.Across);

    internal float Up(UnitsNet.Length length, double perInch) => (float)(Reduced.ToPaper(length).Inches.ToDouble() * perInch / Paper.Stretch.Up);

    // --- [LAYOUTS]

    internal IO<PagePrint> On(RhinoPageView page)
        => from extent in Layouts.Extent(page)
           from tolerance in IO.lift(() => Quantities.From(page.Document.PageAbsoluteTolerance, page.Document.PageUnits)).OnMainThread
           from current in IO.lift(Fault.Unless(Page.ForAll(planned => extent.Width >= planned.Width - tolerance && extent.Width <= planned.Width + tolerance
               && extent.Height >= planned.Height - tolerance && extent.Height <= planned.Height + tolerance),
               RhinoReason.Mismatched, (extent, Page)))
           select this with { Page = extent };

    [Description("Finds what this print can't draw true, before any paper is used. Finest is the most of the model one dot may cover")]
    public IO<PrintPreflight> Preflight(RhinoPageView page, Option<UnitsNet.Length> finest = default)
        => (from doc in Calls.Of(() => page.Document)
            from print in On(page)
            from cropped in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, LockedObjects = true, ReferenceObjects = true,
            }))
                .Filter(row => Conversions.Present(row.Geometry.GetBoundingBox(accurate: true))
                    .Exists(box => !print.Keeps(Bounds(box, row is DetailViewObject ? LengthUnit.Millimeters : doc.PageUnits))))
                .Map(static row => row.Id).Strict())
            from details in Details.Read(new DetailSource.Page(page))
            let scales = details.Map(static row => (Detail: row.Id, Scale: row.State.Scale.Filter(_ => row.Viewport.IsParallelProjection))).Strict()
            from hatches in details.MapM(row => Details.Hatches(doc, row.Id).Map(found =>
                found.Filter(static hatch => hatch.FollowsPaper).Map(hatch => (Detail: row.Id, Hatch: hatch)).Strict()))
            from pens in print.Reduced.IsFull ? IO.pure(Seq<Guid>()) : SectionPens.Of(doc, page).Map(static pens => pens.Kept)
            select new PrintPreflight(cropped,
                scales.Filter(static row => row.Scale.IsNone).Map(static row => row.Detail).Strict(),
                scales.Choose(row => row.Scale.Map(print.Dot).Filter(dot => finest.Exists(size => size < dot)).Map(dot => (row.Detail, Dot: dot))).Strict(),
                hatches.Flatten().Strict(), pens)).Bracket().OnMainThread;

    private static SheetBounds Bounds(BoundingBox box, LengthUnit units)
        => new(Quantities.From(box.Min.X, units), Quantities.From(box.Min.Y, units), Quantities.From(box.Max.X, units), Quantities.From(box.Max.Y, units));

    // --- [CAPTURE]

    internal Step<ViewCaptureSettings> Applied => Step.Write<ViewCaptureSettings>(settings => IO.lift(() => Write(settings)));

    private Fin<Unit> Write(ViewCaptureSettings settings) {
        SheetBounds reached = Paper.Printable;
        bool placed = settings.SetMargins(UnitSystem.Millimeters, Millimeters(reached.Left), Millimeters(Paper.Height - reached.Top),
            Millimeters(Paper.Width - reached.Right), Millimeters(reached.Bottom)) && Viewports.Fits(settings.CropRectangle, settings.MediaSize);
        return Fault.Unless(placed, RhinoReason.Declined, reached).Map(_ => {
            (settings.HorizontalScale, settings.VerticalScale) = (1d / Paper.Stretch.Across, 1d / Paper.Stretch.Up);
            return Page.IsSome ? Laid(settings) : Scale.Match(
                Some: scale => settings.SetModelScaleToValue(scale.ModelPerPaper), None: () => settings.SetModelScaleToFit(promptOnChange: false));
        });
    }

    private Unit Laid(ViewCaptureSettings settings) {
        ((UnitsNet.Length x, UnitsNet.Length y), UnitsNet.Length nonzero, double ratio) = (Corner, UnitsNet.Length.FromInches(0.01d / Density), Reduced.PaperPerModel);
        settings.SetModelScaleToValue(Reduced.ModelPerPaper);
        settings.OffsetAnchor = ViewCaptureSettings.AnchorLocation.LowerLeft;
        settings.SetOffset(UnitSystem.Millimeters, fromMargin: false,
            Millimeters(x + Reduced.ToPaper(Paper.Printable.Left) + nonzero), Millimeters(y + Reduced.ToPaper(Paper.Printable.Bottom) + nonzero));
        ScaleItems(settings, ratio);
        settings.MatchLinetypePatternDefinition = false;
        return unit;
    }

    internal static void ScaleItems(ViewCaptureSettings settings, double ratio) {
        settings.WireThicknessScale = ratio;
        settings.PointSizeMillimeters *= ratio;
        settings.ArrowheadSizeMillimeters *= ratio;
        settings.TextDotPointSize *= ratio;
    }

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    internal IO<T> Held<T>(RhinoPageView page, double standard, IO<T> body)
        => Reduced.IsFull ? body : (
            from doc in Calls.Of(() => page.Document)
            from pens in SectionPens.Of(doc, page)
            from thinned in IO.lift(() => toHashMap(pens.Held.Map(pen => (pen.Object, Seq(AttributeSteps.SectionStyle(doc, Thinned(pen.Style, pen.Width, standard)))))))
            from value in thinned.IsEmpty ? body : new StyleOverride(Objects: thinned).Within(doc, body)
            select value).OnMainThread;

    private SectionStyle Thinned(SectionStyle style, double width, double standard) {
        style.HatchPatternPlotWeightMillimeters = width switch {
            > 0d => width * Reduced.PaperPerModel,
            0d => standard * Reduced.PaperPerModel,
            _ => width,
        };
        return style;
    }
}

internal sealed record SectionPens(Seq<(Guid Object, SectionStyle Style, double Width)> Held, Seq<Guid> Kept) {
    internal static IO<SectionPens> Of(RhinoDoc doc, RhinoPageView page)
        => (from details in IO.lift(() => Conversions.Rows(page.GetDetailViews()))
            from hatches in details.MapM(detail => Details.Hatches(doc, detail.Id))
            from planes in IO.lift(() => toSeq(details.Bind(detail => Details.Cutting(doc, detail)).DistinctBy(static plane => plane.Id)).Strict())
            let cut = hatches.Flatten().Filter(static hatch => hatch.Pattern.FillType is HatchPatternFillType.Lines)
                .Choose(static hatch => hatch.SectionPen.Map(pen => (hatch.Object, Pen: pen)))
            from styled in toSeq(cut.GroupBy(static row => row.Object, static row => row.Pen)).Strict()
                .MapM(rows => Styled(doc, rows.Key, toSeq(rows).Distinct().Strict(), planes).Map(pen => (Object: rows.Key, Pen: pen)))
            select new SectionPens(
                styled.Choose(static row => row.Pen.Map(pen => (row.Object, pen.Style, pen.Width))).Strict(),
                styled.Filter(static row => row.Pen.IsNone).Map(static row => row.Object).Strict())).OnMainThread;

    private static IO<Option<(SectionStyle Style, double Width)>> Styled(RhinoDoc doc, Guid id, Seq<PlotWeight> pens, Seq<ClippingPlaneObject> planes)
        => Scopes.Acquired(IO.lift(() => Optional(doc.Objects.FindId(id))
                .Filter(row => pens.Count is 1 && row is not InstanceObject && !row.IsReference
                    && (planes.Count is 1 || row.Attributes.SectionAttributesSource is not ObjectSectionAttributesSource.FromSectioner))
                .Bind(row => Optional(row.Attributes.ComputedSectionStyle(doc, planes[0].Attributes, computeColors: false, Guid.Empty)))))
            .Map(found => found.Map(style => (style, pens[0].ToHost())));
}
