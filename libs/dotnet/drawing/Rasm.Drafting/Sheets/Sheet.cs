using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using System.ComponentModel;
using System.Globalization;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FrameMark {
    public sealed record Stroke(LineWeight Weight, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points) : FrameMark;

    public sealed record Label(string Text, (UnitsNet.Length X, UnitsNet.Length Y) Center, UnitsNet.Length Height) : FrameMark;
}

public sealed record Sheet {

    // --- [FORMAT]

    public Sheet(SheetSize size, SheetOrientation orientation, DraftingConvention convention) {
        (Size, Orientation, Convention) = (size, orientation, convention);
        Extent = orientation.Extent(size);
        Field = Bounds(Extent, convention);
        Columns = Divisions(Extent.Width, Field.Left, Field.Right);
        Rows = Divisions(Extent.Height, Field.Bottom, Field.Top);
        AllEdges = convention.TopRightZonesUpTo.ForAll(limit => size.Sides.Short > limit);
    }

    public SheetSize Size { get; }
    public SheetOrientation Orientation { get; }
    public DraftingConvention Convention { get; }
    public (UnitsNet.Length Width, UnitsNet.Length Height) Extent { get; }
    public (UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) Field { get; }
    public (UnitsNet.Length Width, UnitsNet.Length Height) FieldExtent => (Field.Right - Field.Left, Field.Top - Field.Bottom);

    private static (UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) Bounds(
        (UnitsNet.Length Width, UnitsNet.Length Height) extent, DraftingConvention convention) {
        UnitsNet.Length left = UnitMath.Min(convention.Binding, extent.Width);
        UnitsNet.Length bottom = UnitMath.Min(convention.Border, extent.Height);
        return (left, bottom, UnitMath.Max(left, extent.Width - convention.Border), UnitMath.Max(bottom, extent.Height - convention.Border));
    }

    public static Option<Sheet> Match(Seq<SheetSize> sizes, UnitsNet.Length width, UnitsNet.Length height, UnitsNet.Length tolerance)
        => DraftingConvention.Positive(width) && DraftingConvention.Positive(height) && DraftingConvention.Measured(tolerance)
            ? (from size in sizes
               from orientation in toSeq(SheetOrientation.Items)
               let extent = orientation.Extent(size)
               where extent.Width.Equals(width, tolerance) && extent.Height.Equals(height, tolerance)
               select size.Sheet(orientation)).Head
            : None;

    public Option<DrawingScale> FitScale(
        ScaleSeries series, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default) {
        UnitsNet.Length inset = margin.IfNone(UnitsNet.Length.Zero);
        return DraftingConvention.Measured(inset)
            ? series.Fit((FieldExtent.Width - inset * 2, FieldExtent.Height - inset * 2), (modelWidth, modelHeight))
            : None;
    }

    public static Option<Sheet> Fit(
        Seq<SheetSize> sizes, DrawingScale scale, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default) {
        UnitsNet.Length width = scale.ToPaper(modelWidth);
        UnitsNet.Length height = scale.ToPaper(modelHeight);
        return toSeq(Candidates(sizes, (modelWidth, modelHeight), margin)
            .Filter(candidate => candidate.Field.Width >= width && candidate.Field.Height >= height)
            .OrderBy(static candidate => candidate.Priority))
            .Head.Map(static candidate => candidate.Size.Sheet(candidate.Orientation));
    }

    public static Option<(Sheet Sheet, DrawingScale Scale)> Fit(
        Seq<SheetSize> sizes, ScaleSeries series, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default)
        => toSeq(Candidates(sizes, (modelWidth, modelHeight), margin)
            .Choose(candidate => series.Fit(candidate.Field, (modelWidth, modelHeight)).Map(scale => (candidate, scale)))
            .OrderByDescending(static fitted => fitted.scale)
            .ThenBy(static fitted => fitted.candidate.Priority))
            .Head.Map(static fitted => (fitted.candidate.Size.Sheet(fitted.candidate.Orientation), fitted.scale));

    private static Seq<(SheetSize Size, SheetOrientation Orientation, (UnitsNet.Length Width, UnitsNet.Length Height) Field,
        (UnitsNet.Area Area, bool Rotated) Priority)> Candidates(
        Seq<SheetSize> sizes, (UnitsNet.Length Width, UnitsNet.Length Height) model, Option<UnitsNet.Length> margin) {
        UnitsNet.Length inset = margin.IfNone(UnitsNet.Length.Zero);
        return DraftingConvention.Measured(model.Width) && DraftingConvention.Measured(model.Height) && DraftingConvention.Measured(inset)
            ? from size in sizes
              from orientation in toSeq(SheetOrientation.Items)
              let extent = orientation.Extent(size)
              let bounds = Bounds(extent, size.Convention)
              select (size, orientation, (bounds.Right - bounds.Left - inset * 2, bounds.Top - bounds.Bottom - inset * 2),
                  (size.Area, (extent.Width >= extent.Height) != (model.Width >= model.Height)))
            : [];
    }

    public Fin<(int Width, int Height)> Pixels(double dpi, MidpointRounding rounding = MidpointRounding.AwayFromZero)
        => dpi is > 0d and < double.PositiveInfinity && Enum.IsDefined(rounding)
            ? (QuantityValue.Round(Extent.Width.Inches * dpi, rounding), QuantityValue.Round(Extent.Height.Inches * dpi, rounding)) switch {
                (var width, var height) when width >= 1 && width <= int.MaxValue && height >= 1 && height <= int.MaxValue => ((int)width, (int)height),
                _ => new DraftingReason.PixelDensity(dpi, Extent.Width, Extent.Height),
            }
            : new DraftingReason.PixelDensity(dpi, Extent.Width, Extent.Height);

    // --- [ZONES]

    public Seq<UnitsNet.Length> Columns { get; }
    public Seq<UnitsNet.Length> Rows { get; }
    public int ColumnCount => Columns.Count + 1;
    public int RowCount => Rows.Count + 1;
    public bool AllEdges { get; }

    public string Column(int index) => (Ordered(Convention.ColumnOrder, Columns.Count, index) + 1).ToString(CultureInfo.InvariantCulture);

    public string Row(int index) {
        (int cycle, int letter) = int.DivRem(Ordered(Convention.RowOrder, Rows.Count, index), Convention.ZoneLetters.Length);
        return new(Convention.ZoneLetters[letter], cycle + 1);
    }

    public Option<string> Locate(UnitsNet.Length x, UnitsNet.Length y)
        => from row in Zone(Rows, (Field.Bottom, Field.Top), y)
           from column in Zone(Columns, (Field.Left, Field.Right), x)
           select Row(row) + Column(column);

    public Option<(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top)> ZoneBounds(int row, int column)
        => from horizontal in Zone(Columns, (Field.Left, Field.Right), column)
           from vertical in Zone(Rows, (Field.Bottom, Field.Top), row)
           select (horizontal.Near, vertical.Near, horizontal.Far, vertical.Far);

    public Option<(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top)> ZoneBounds(string reference) {
        ReadOnlySpan<char> span = reference.AsSpan().Trim();
        int split = span.IndexOfAnyInRange('0', '9');
        ReadOnlySpan<char> rowText = split > 0 ? span[..split] : [];
        ReadOnlySpan<char> columnText = split > 0 ? span[split..] : [];
        int alphabet = Convention.ZoneLetters.Length;
        return rowText is [var symbol, ..]
            && Convention.ZoneLetters.IndexOf(symbol, StringComparison.OrdinalIgnoreCase) is >= 0 and var letter
            && !rowText.ContainsAnyExcept(char.ToUpperInvariant(symbol), char.ToLowerInvariant(symbol))
            && (long)(rowText.Length - 1) * alphabet + letter is var row && row <= Rows.Count
            && columnText is [>= '1' and <= '9', ..]
            && int.TryParse(columnText, NumberStyles.None, CultureInfo.InvariantCulture, out int columnNumber)
            && columnNumber >= 1 && columnNumber <= ColumnCount
                ? ZoneBounds(
                    Ordered(Convention.RowOrder, Rows.Count, (int)row),
                    Ordered(Convention.ColumnOrder, Columns.Count, columnNumber - 1))
                : None;
    }

    private Seq<UnitsNet.Length> Divisions(UnitsNet.Length side, UnitsNet.Length near, UnitsNet.Length far)
        => toSeq(Convention.Divisions(side, near, far).Filter(at => at > near && at < far).Distinct().Order()).Strict();

    private static int Ordered(ListSortDirection order, int count, int index)
        => order switch {
            ListSortDirection.Ascending => index,
            ListSortDirection.Descending => count - index,
        };

    private static Option<int> Zone(Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span, UnitsNet.Length coordinate)
        => coordinate >= span.Near && coordinate <= span.Far ? divisions.AsSpan().BinarySearch(coordinate) switch {
            < 0 and var insertion => ~insertion,
            var boundary => boundary + 1,
        } : None;

    private static Option<(UnitsNet.Length Near, UnitsNet.Length Far)> Zone(
        Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span, int index)
        => index >= 0 && index <= divisions.Count
            ? (index is 0 ? span.Near : divisions[index - 1], index == divisions.Count ? span.Far : divisions[index])
            : None;

    // --- [FRAME]

    public Seq<FrameMark> Frame {
        get {
            (UnitsNet.Length width, UnitsNet.Length height) = Extent;
            (UnitsNet.Length left, UnitsNet.Length bottom, UnitsNet.Length right, UnitsNet.Length top) = Field;
            Option<UnitsNet.Length> reach = Convention.Centering.Map(static centering => centering.Reach);
            Option<UnitsNet.Length> blocked = Convention.Centering.Map(centering => width / 2 < right - centering.TitleBlock ? centering.Reach : UnitsNet.Length.Zero);
            return Seq<FrameMark>(new FrameMark.Stroke(LineWeight.ExtraWide, [(left, bottom), (right, bottom), (right, top), (left, top), (left, bottom)]))
                + Edges(Columns, (left, right), width, Column, static (along, across) => (along, across), [(top, height, reach), (bottom, UnitsNet.Length.Zero, blocked)])
                + Edges(Rows, (bottom, top), height, Row, static (along, across) => (across, along), [(right, width, reach), (left, UnitsNet.Length.Zero, reach)]);
        }
    }

    private Seq<FrameMark> Edges(
        Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span, UnitsNet.Length edge,
        Func<int, string> label, Func<UnitsNet.Length, UnitsNet.Length, (UnitsNet.Length X, UnitsNet.Length Y)> at,
        Seq<(UnitsNet.Length Inner, UnitsNet.Length Outer, Option<UnitsNet.Length> Reach)> bands) {
        Seq<(string Text, UnitsNet.Length Center)> labels = toSeq(Range(0, divisions.Count + 1))
            .Choose(index => Zone(divisions, span, index).Map(zone => (label(index), zone.Near / 2 + zone.Far / 2))).Strict();
        return (from band in AllEdges ? bands : bands.Take(1)
                let center = (band.Inner + band.Outer) / 2
                from mark in divisions.Map<FrameMark>(division => new FrameMark.Stroke(LineWeight.Wide, [at(division, band.Inner), at(division, band.Outer)]))
                    + labels.Map<FrameMark>(zone => new FrameMark.Label(zone.Text, at(zone.Center, center), Convention.Lettering.ZoneHeight))
                select mark)
            + bands.Choose(band => band.Reach.Map<FrameMark>(inward => new FrameMark.Stroke(
                LineWeight.ExtraWide, [at(edge / 2, band.Outer), at(edge / 2, band.Inner < band.Outer ? band.Inner - inward : band.Inner + inward)])));
    }
}
