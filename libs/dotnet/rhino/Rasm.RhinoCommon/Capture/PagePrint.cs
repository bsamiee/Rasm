using System.Drawing;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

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

public closed record PrintDeviation {
    public sealed record Cropped(Guid Object) : PrintDeviation;

    public sealed record Unscaled(Guid Detail) : PrintDeviation;

    public sealed record Unresolved(Guid Detail, UnitsNet.Length Dot) : PrintDeviation;

    public sealed record PaperHatch(Guid Detail, DetailHatch Hatch) : PrintDeviation;

    public sealed record SectionPen(Guid Object) : PrintDeviation;
}

public sealed record PagePrint {
    private PagePrint((UnitsNet.Length Width, UnitsNet.Length Height) page, PrintPaper paper, DrawingScale scale, double density, Size media)
        => (Page, Paper, Scale, Density, Media) = (page, paper, scale, density, media);

    public (UnitsNet.Length Width, UnitsNet.Length Height) Page { get; }
    public PrintPaper Paper { get; }
    public DrawingScale Scale { get; init; }
    public double Density { get; }
    public Size Media { get; }
    public PrinterStretch Stretch { get; init; } = PrinterStretch.None;

    public static Fin<PagePrint> Validated((UnitsNet.Length Width, UnitsNet.Length Height) page, PrintPaper paper, DrawingScale scale, double density)
        => from sized in Fault.Unless(page.Width > UnitsNet.Length.Zero && page.Height > UnitsNet.Length.Zero, RhinoReason.OutOfRange, page)
           from printable in Fault.Unless(paper.Printable.Width > UnitsNet.Length.Zero && paper.Printable.Height > UnitsNet.Length.Zero, RhinoReason.OutOfRange, paper)
           from media in CaptureRequest.Pixels(paper.Width.Inches.ToDouble(), paper.Height.Inches.ToDouble(), density, MidpointRounding.ToEven)
           select new PagePrint(page, paper, scale, density, media);

    public static Option<PagePrint> Fitted(
        (UnitsNet.Length Width, UnitsNet.Length Height) page, SheetBounds area, Seq<PrintPaper> papers, ScaleSeries series, double density)
        => toSeq(papers.Choose(paper => Validated(page, paper, DrawingScale.Full, density).ToOption().Bind(print => print.Fitted(series, area)))
            .OrderByDescending(static print => print.Scale).ThenBy(static print => print.Paper.Width * print.Paper.Height)).Head;

    // --- [PAPER]

    private (UnitsNet.Length X, UnitsNet.Length Y) Corner
        => ((Paper.Width - Scale.ToPaper(Page.Width)) / 2, (Paper.Height - Scale.ToPaper(Page.Height)) / 2);

    internal (double Across, double Up) Reduction => (Scale.PaperPerModel * Stretch.Horizontal, Scale.PaperPerModel * Stretch.Vertical);

    public SheetBounds Extent => OnPaper(new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Page.Width, Page.Height));

    public SheetBounds OnPaper(SheetBounds area) {
        (UnitsNet.Length x, UnitsNet.Length y) = Corner;
        return new(x + Scale.ToPaper(area.Left), y + Scale.ToPaper(area.Bottom), x + Scale.ToPaper(area.Right), y + Scale.ToPaper(area.Top));
    }

    internal (UnitsNet.Length X, UnitsNet.Length Y) Inked((UnitsNet.Length X, UnitsNet.Length Y) at) {
        (UnitsNet.Length x, UnitsNet.Length y) = Corner;
        SheetBounds reached = Paper.Printable;
        return (Stretched(x + Scale.ToPaper(at.X), (reached.Left + reached.Right) / 2, Stretch.Horizontal),
            Stretched(y + Scale.ToPaper(at.Y), (reached.Bottom + reached.Top) / 2, Stretch.Vertical));

        static UnitsNet.Length Stretched(UnitsNet.Length place, UnitsNet.Length middle, double factor) => middle + (place - middle) * factor;
    }

    public bool Keeps(SheetBounds area) {
        (UnitsNet.Length left, UnitsNet.Length bottom) = Inked((area.Left, area.Bottom));
        (UnitsNet.Length right, UnitsNet.Length top) = Inked((area.Right, area.Top));
        SheetBounds reached = Paper.Printable.Inset(UnitsNet.Length.FromInches(-0.5d / Density));
        return left >= reached.Left && bottom >= reached.Bottom && right <= reached.Right && top <= reached.Top;
    }

    public Option<PagePrint> Fitted(ScaleSeries series, SheetBounds area)
        => toSeq(series.Members.OrderDescending()).Map(scale => this with { Scale = scale }).Find(print => print.Keeps(area));

    public UnitsNet.Length Dot(DrawingScale detail) => detail.Compose(Scale).ToModel(UnitsNet.Length.FromInches(1d / Density));

    // --- [PREFLIGHT]

    public IO<Seq<PrintDeviation>> Preflight(RhinoPageView page, Option<UnitsNet.Length> finest = default)
        => (from doc in Calls.Of(() => page.Document)
            from cropped in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, LockedObjects = true, ReferenceObjects = true,
            }))
                .Filter(row => Conversions.Present(row.Geometry.GetBoundingBox(accurate: true))
                    .Exists(box => !Keeps(Bounds(box, row is DetailViewObject ? LengthUnit.Millimeters : doc.PageUnits))))
                .Map<PrintDeviation>(static row => new PrintDeviation.Cropped(row.Id)).Strict())
            from details in Details.Read(new DetailSource.Page(page))
            let scaled = details.Choose(row => row.State.Scale.Filter(_ => row.Viewport.IsParallelProjection).Match(
                Some: scale => finest.Filter(size => size < Dot(scale)).Map<PrintDeviation>(_ => new PrintDeviation.Unresolved(row.Id, Dot(scale))),
                None: () => Some<PrintDeviation>(new PrintDeviation.Unscaled(row.Id))))
            from hatches in details.MapM(row => Details.Hatches(doc, row.Id).Map(found =>
                found.Filter(static hatch => hatch.FollowsPaper).Map<PrintDeviation>(hatch => new PrintDeviation.PaperHatch(row.Id, hatch)).Strict()))
            from pens in Scale.IsFull ? IO.pure(Seq<Guid>()) : SectionPens.Of(doc, page).Map(static pens => pens.Kept)
            select (cropped + scaled + hatches.Flatten() + pens.Map<PrintDeviation>(static id => new PrintDeviation.SectionPen(id))).Strict()).Bracket().OnMainThread;

    private static SheetBounds Bounds(BoundingBox box, LengthUnit units)
        => new(Quantities.From(box.Min.X, units), Quantities.From(box.Min.Y, units), Quantities.From(box.Max.X, units), Quantities.From(box.Max.Y, units));

    // --- [CAPTURE]

    internal CaptureRequest Request(Seq<Step<ViewCaptureSettings>> steps) {
        (UnitsNet.Length x, UnitsNet.Length y) = Corner;
        UnitsNet.Length nonzero = UnitsNet.Length.FromInches(0.01d / Density);
        return new(Density, [
            CaptureRequest.Margins(Paper.Margins),
            CaptureRequest.Scaled(Scale),
            CaptureRequest.Offset(ViewCaptureSettings.AnchorLocation.LowerLeft, fromMargin: false,
                x + Scale.ToPaper(Paper.Margins.Left) + nonzero, y + Scale.ToPaper(Paper.Margins.Bottom) + nonzero),
            Step.Write<ViewCaptureSettings>(settings => IO.lift(() => {
                double ratio = Scale.PaperPerModel;
                settings.WireThicknessScale = ratio;
                settings.PointSizeMillimeters *= ratio;
                settings.ArrowheadSizeMillimeters *= ratio;
                settings.TextDotPointSize *= ratio;
                settings.MatchLinetypePatternDefinition = false;
                (settings.HorizontalScale, settings.VerticalScale) = (Stretch.Horizontal, Stretch.Vertical);
            })),
            .. steps,
        ]) { Media = Media };
    }

    internal IO<T> Held<T>(RhinoPageView page, double standard, IO<T> body)
        => Scale.IsFull ? body : (
            from doc in Calls.Of(() => page.Document)
            from pens in SectionPens.Of(doc, page)
            from thinned in IO.lift(() => toHashMap(pens.Held.Map(pen => (pen.Object, Seq(AttributeSteps.SectionStyle(doc, Reduced(pen.Style, pen.Width, standard)))))))
            from value in thinned.IsEmpty ? body : StyleHolds.Within(doc, new StyleOverride(Objects: thinned), new HoldScope(), body)
            select value).OnMainThread;

    private SectionStyle Reduced(SectionStyle style, double width, double standard) {
        style.HatchPatternPlotWeightMillimeters = width switch {
            > 0d => width * Scale.PaperPerModel,
            0d => standard * Scale.PaperPerModel,
            _ => width,
        };
        return style;
    }
}
