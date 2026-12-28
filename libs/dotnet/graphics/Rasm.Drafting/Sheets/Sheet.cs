using System.Globalization;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Sheet {
    private readonly Seq<UnitsNet.Length> _columns;
    private readonly Seq<UnitsNet.Length> _rows;

    public Sheet(SheetSize size, SheetOrientation orientation, Option<DraftingConvention> convention = default) {
        (Size, Orientation, Convention) = (size, orientation, convention.IfNone(size.Convention));
        Extent = orientation.Extent(size);
        SheetFrame frame = Convention.Frame;
        UnitsNet.Length border = frame.Border.At(size);
        (UnitsNet.Length left, UnitsNet.Length bottom) = (UnitMath.Min(frame.Binding, Extent.Width), UnitMath.Min(border, Extent.Height));
        DrawingSpace = new(left, bottom, UnitMath.Max(left, Extent.Width - border), UnitMath.Max(bottom, Extent.Height - border));
        _columns = frame.Zones.Map(grid => grid.Divisions(Extent.Width, DrawingSpace.Left, DrawingSpace.Right)).IfNone([]);
        _rows = frame.Zones.Map(grid => grid.Divisions(Extent.Height, DrawingSpace.Bottom, DrawingSpace.Top)).IfNone([]);
    }

    public SheetSize Size { get; }
    public SheetOrientation Orientation { get; }
    public DraftingConvention Convention { get; }
    public (UnitsNet.Length Width, UnitsNet.Length Height) Extent { get; }
    public SheetBounds DrawingSpace { get; }
    public LineGroup Lines => Convention.Lines.At(Size);

    // --- [FITTING]

    public static Option<Sheet> Match(Seq<SheetSize> sizes, UnitsNet.Length width, UnitsNet.Length height, UnitsNet.Length tolerance)
        => SheetBounds.Positive(width) && SheetBounds.Positive(height) && SheetBounds.Measured(tolerance)
            ? (from size in sizes
               from orientation in toSeq(SheetOrientation.Items)
               let extent = orientation.Extent(size)
               where extent.Width.Equals(width, tolerance) && extent.Height.Equals(height, tolerance)
               select new Sheet(size, orientation)).Head
            : None;

    public Option<DrawingScale> FitScale(
        ScaleSeries series, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default)
        => margin.IfNone(UnitsNet.Length.Zero) is var inset && SheetBounds.Measured(inset) && DrawingSpace.Inset(inset) is var area
            ? series.Fit((area.Width, area.Height), (modelWidth, modelHeight))
            : None;

    public static Option<(Sheet Sheet, DrawingScale Scale)> Fit(
        Seq<SheetSize> sizes, ScaleSeries series, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default)
        => toSeq(sizes.Bind(size => toSeq(SheetOrientation.Items).Map(orientation => new Sheet(size, orientation)))
            .Choose(sheet => sheet.FitScale(series, modelWidth, modelHeight, margin).Map(scale => (Sheet: sheet, Scale: scale)))
            .OrderByDescending(static fitted => fitted.Scale)
            .ThenBy(static fitted => fitted.Sheet.Size.Area)
            .ThenBy(fitted => (fitted.Sheet.Extent.Width >= fitted.Sheet.Extent.Height) != (modelWidth >= modelHeight)))
            .Head;

    public Fin<(int Width, int Height)> Pixels(double dpi, MidpointRounding rounding = MidpointRounding.AwayFromZero)
        => dpi is > 0d and < double.PositiveInfinity && Enum.IsDefined(rounding)
            ? (QuantityValue.Round(Extent.Width.Inches * dpi, rounding), QuantityValue.Round(Extent.Height.Inches * dpi, rounding)) switch {
                (var width, var height) when width >= 1 && width <= int.MaxValue && height >= 1 && height <= int.MaxValue => ((int)width, (int)height),
                _ => Fault.Of(DraftingReason.Range, dpi),
            }
            : Fault.Of(DraftingReason.Range, dpi);

    // --- [ZONES]

    public Seq<(string Reference, SheetBounds Bounds)> Zones
        => (from grid in Convention.Frame.Zones.ToSeq()
            from row in Spans(_rows, (DrawingSpace.Bottom, DrawingSpace.Top)).Map((span, index) => (Span: span, Name: grid.Row(index, _rows.Count + 1)))
            from column in Spans(_columns, (DrawingSpace.Left, DrawingSpace.Right)).Map((span, index) => (Span: span, Name: Column(grid, index)))
            select (row.Name + column.Name, new SheetBounds(column.Span.Near, row.Span.Near, column.Span.Far, row.Span.Far))).Strict();

    public Option<string> Locate(UnitsNet.Length x, UnitsNet.Length y)
        => from grid in Convention.Frame.Zones
           where DrawingSpace.Contains(x, y)
           select grid.Row(_rows.Count(at => at <= y), _rows.Count + 1) + Column(grid, _columns.Count(at => at <= x));

    public Option<SheetBounds> ZoneBounds(string reference) {
        string wanted = reference.Trim();
        return Zones.Find(zone => string.Equals(zone.Reference, wanted, StringComparison.OrdinalIgnoreCase)).Map(static zone => zone.Bounds);
    }

    private string Column(ZoneGrid grid, int index) => (ZoneGrid.Ordered(grid.Columns, _columns.Count + 1, index) + 1).ToString(CultureInfo.InvariantCulture);

    private static Seq<(UnitsNet.Length Near, UnitsNet.Length Far)> Spans(Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span)
        => span.Near.Cons(divisions).Zip(divisions.Add(span.Far)).Map(static pair => (Near: pair.First, Far: pair.Second)).Strict();

    // --- [MARKS]

    public DrawingMarks Frame {
        get {
            SheetFrame frame = Convention.Frame;
            (UnitsNet.Length width, UnitsNet.Length height) = Extent;
            (UnitsNet.Length left, UnitsNet.Length bottom, UnitsNet.Length right, UnitsNet.Length top) = DrawingSpace;
            StrokeStyle thin = frame.GridLine;
            bool titled = Convention.TitleBlocks.Exists(forms => width / 2 >= right - forms.At(Size).Width);
            return new DrawingMarks([(frame.FrameLine, DrawingSpace.Outline)])
                + Edges(_columns, (left, right), width / 2, Column, static (along, across) => (along, across), (top, height), (bottom, UnitsNet.Length.Zero), !titled)
                + Edges(_rows, (bottom, top), height / 2, (grid, index) => grid.Row(index, _rows.Count + 1), static (along, across) => (across, along),
                    (right, width), (left, UnitsNet.Length.Zero), reachesIn: true)
                + new DrawingMarks(frame.Trimming.ToSeq().Bind(mark =>
                    from x in Seq((At: UnitsNet.Length.Zero, Toward: 1), (At: width, Toward: -1))
                    from y in Seq((At: UnitsNet.Length.Zero, Toward: 1), (At: height, Toward: -1))
                    select (thin, Seq<(UnitsNet.Length X, UnitsNet.Length Y)>(
                            (mark.Long, UnitsNet.Length.Zero), (mark.Long, mark.Short), (mark.Short, mark.Short), (mark.Short, mark.Long), (UnitsNet.Length.Zero, mark.Long))
                        .Map(corner => (x.At + corner.X * x.Toward, y.At + corner.Y * y.Toward)))));
        }
    }

    public DrawingMarks TitleBlock(TitleBlock block, TitleBlockForm form, StyleMetrics style)
        => form.Marks(block, style).Moved(DrawingSpace.Right - form.Width, DrawingSpace.Bottom);

    public DrawingMarks RevisionTable(Seq<Revision> revisions, RevisionTableForm form, StyleMetrics style)
        => form.Marks(revisions, style).Moved(DrawingSpace.Right - form.Width, DrawingSpace.Top);

    private DrawingMarks Edges(
        Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span, UnitsNet.Length middle,
        Func<ZoneGrid, int, string> label, Func<UnitsNet.Length, UnitsNet.Length, (UnitsNet.Length X, UnitsNet.Length Y)> at,
        (UnitsNet.Length Inner, UnitsNet.Length Outer) first, (UnitsNet.Length Inner, UnitsNet.Length Outer) second, bool reachesIn) {
        SheetFrame frame = Convention.Frame;
        StrokeStyle thin = frame.GridLine;
        Seq<(ZoneGrid Grid, UnitsNet.Length Inner, UnitsNet.Length Outer)> bands = frame.Zones.ToSeq()
            .Bind(grid => (grid.AllEdges.At(Size) ? Seq(first, second) : Seq(first)).Map(band => (grid, band.Inner, band.Outer)));
        return new(
            bands.Bind(band => divisions.Map(division => (Style: thin, Points: Seq(at(division, band.Inner), at(division, band.Outer)))))
                + frame.Centring.ToSeq().Bind(mark => Seq((Band: first, Reaches: true), (Band: second, Reaches: reachesIn)).Map(edge => {
                    UnitsNet.Length reach = edge.Reaches ? mark.Reach : UnitsNet.Length.Zero;
                    return (Style: (StrokeStyle)mark.Line, Points: Seq(at(middle, edge.Band.Outer), at(middle, edge.Band.Inner < edge.Band.Outer ? edge.Band.Inner - reach : edge.Band.Inner + reach)));
                })),
            bands.Bind(band => Spans(divisions, span).Map((zone, index) =>
                (label(band.Grid, index), at((zone.Near + zone.Far) / 2, (band.Inner + band.Outer) / 2), band.Grid.TextHeight, LabelAnchor.Center))));
    }
}
