using System.ComponentModel;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SizeTable<T>(T Value, params Seq<(UnitsNet.Length ShortSideAbove, T Value)> Larger) {
    public T At(SheetSize size) => Larger.Filter(row => size.Sides.Short > row.ShortSideAbove).Last.Map(static row => row.Value).IfNone(Value);

    public static implicit operator SizeTable<T>(T value) => new(value);
}

public sealed record SheetBounds(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) {
    public UnitsNet.Length Width => Right - Left;
    public UnitsNet.Length Height => Top - Bottom;
    public (UnitsNet.Length X, UnitsNet.Length Y) Center => (Left / 2 + Right / 2, Bottom / 2 + Top / 2);
    public Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Outline => [(Left, Bottom), (Right, Bottom), (Right, Top), (Left, Top), (Left, Bottom)];

    public SheetBounds Inset(UnitsNet.Length margin) => new(Left + margin, Bottom + margin, Right - margin, Top - margin);
    public SheetBounds Moved(UnitsNet.Length x, UnitsNet.Length y) => new(Left + x, Bottom + y, Right + x, Top + y);

    public bool Contains(UnitsNet.Length x, UnitsNet.Length y) => x >= Left && x <= Right && y >= Bottom && y <= Top;

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
    internal static bool Positive(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length > UnitsNet.Length.Zero;
}

public enum ZoneDivision {
    Centered,
    Even,
    Modular,
}

public sealed record ZoneGrid {
    private ZoneGrid(ZoneDivision division, UnitsNet.Length size, string letters, ListSortDirection rows, ListSortDirection columns, UnitsNet.Length textHeight, SizeTable<bool> allEdges)
        => (Division, Size, Letters, Rows, Columns, TextHeight, AllEdges) = (division, size, letters, rows, columns, textHeight, allEdges);

    public ZoneDivision Division { get; }
    public UnitsNet.Length Size { get; }
    public string Letters { get; }
    public ListSortDirection Rows { get; }
    public ListSortDirection Columns { get; }
    public UnitsNet.Length TextHeight { get; }
    public SizeTable<bool> AllEdges { get; }
    public Option<Clause> Source { get; private init; }

    // --- [PUBLISHED]

    public static readonly ZoneGrid Iso5457 = new(
        ZoneDivision.Centered, UnitsNet.Length.FromMillimeters(50), RevisionScheme.Iso7200.Letters, ListSortDirection.Descending, ListSortDirection.Ascending,
        UnitsNet.Length.FromMillimeters(3.5m), new(Value: false, (UnitsNet.Length.FromMillimeters(210), true))) { Source = Publication.Iso5457.At("4.4") };
    public static readonly ZoneGrid JisZ8311 = new(
        ZoneDivision.Even, UnitsNet.Length.FromMillimeters(75), RevisionScheme.Iso7200.Letters, ListSortDirection.Descending, ListSortDirection.Ascending,
        UnitsNet.Length.FromMillimeters(3.5m), allEdges: true) { Source = Publication.JisZ8311.At("10") };
    public static readonly ZoneGrid AsmeY14 = new(
        ZoneDivision.Even, UnitsNet.Length.FromInches(5.5m), RevisionScheme.Iso7200.Letters, ListSortDirection.Ascending, ListSortDirection.Descending,
        UnitsNet.Length.FromInches(0.24m), allEdges: true) { Source = Publication.AsmeY14Part1.At("5.5 and Table 4-1") };
    public static readonly ZoneGrid Ncs = new(
        ZoneDivision.Modular, UnitsNet.Length.FromInches(1.5m), RevisionScheme.Iso7200.Letters, ListSortDirection.Ascending, ListSortDirection.Ascending,
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(7, 32)), allEdges: true) { Source = Publication.Ncs.At("UDS 2.3, Drawing Area Coordinate System") };

    [MethodShape]
    public static Fin<ZoneGrid> Validated(
        ZoneDivision division, UnitsNet.Length size, string letters, ListSortDirection rows, ListSortDirection columns, UnitsNet.Length textHeight, SizeTable<bool> allEdges) {
        Seq<char> repeated = toSeq(letters.CountBy(char.ToUpperInvariant).Where(static held => held.Value > 1).Select(static held => held.Key)).Strict();
        return (Fault.Unless(Enum.IsDefined(division) && Enum.IsDefined(rows) && Enum.IsDefined(columns), DraftingReason.Range, (division, rows, columns)),
                Fault.Unless(SheetBounds.Positive(size) && SheetBounds.Positive(textHeight), DraftingReason.Range, (size, textHeight)),
                Fault.Unless(letters.Length > 0, DraftingReason.Empty, nameof(Letters)),
                Fault.Unless(letters.All(char.IsLetter), DraftingReason.Characters, letters),
                Fault.Unless(repeated.IsEmpty, DraftingReason.Repeated, string.Concat(repeated)))
            .Apply((_, _, _, _, _) => new ZoneGrid(division, size, letters, rows, columns, textHeight, allEdges)).As();
    }

    // --- [LABELS]

    internal Seq<UnitsNet.Length> Divisions(UnitsNet.Length side, UnitsNet.Length near, UnitsNet.Length far)
        => (Division switch {
            ZoneDivision.Centered => (int)QuantityValue.Round(side / (Size * 2), MidpointRounding.ToEven) is > 0 and var half
                ? toSeq(Enumerable.Range(1 - half, 2 * half - 1)).Map(step => side / 2 + Size * step) : [],
            ZoneDivision.Even => 2 * (int)QuantityValue.Round(side / (Size * 2), MidpointRounding.ToPositiveInfinity) is > 0 and var count
                ? toSeq(Enumerable.Range(1, count - 1)).Map(step => side / count * step) : [],
            ZoneDivision.Modular => toSeq(Enumerable.Range(1, int.Max(0, (int)QuantityValue.Round((far - near) / Size, MidpointRounding.ToPositiveInfinity) - 1)))
                .Map(step => near + Size * step),
        }).Filter(at => at > near && at < far).Strict();

    internal string Row(int index, int count) {
        (int cycle, int letter) = int.DivRem(Ordered(Rows, count, index), Letters.Length);
        return new(Letters[letter], cycle + 1);
    }

    internal static int Ordered(ListSortDirection order, int count, int index) => order is ListSortDirection.Ascending ? index : count - 1 - index;
}

public sealed record SheetFrame {
    private SheetFrame(UnitsNet.Length binding, SizeTable<UnitsNet.Length> border, LineWidth frameLine, LineWidth gridLine, Option<ZoneGrid> zones = default,
        Option<(UnitsNet.Length Reach, LineWidth Line)> centring = default, Option<(UnitsNet.Length Long, UnitsNet.Length Short)> trimming = default)
        => (Binding, Border, FrameLine, GridLine, Zones, Centring, Trimming) = (binding, border, frameLine, gridLine, zones, centring, trimming);

    public UnitsNet.Length Binding { get; }
    public SizeTable<UnitsNet.Length> Border { get; }
    public LineWidth FrameLine { get; }
    public LineWidth GridLine { get; }
    public Option<ZoneGrid> Zones { get; }
    public Option<(UnitsNet.Length Reach, LineWidth Line)> Centring { get; }
    public Option<(UnitsNet.Length Long, UnitsNet.Length Short)> Trimming { get; }
    public Option<Clause> Source { get; private init; }

    // --- [PUBLISHED]

    public static readonly SheetFrame Iso5457 = new(
        UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), LineWidth.Width070, LineWidth.Width035, ZoneGrid.Iso5457,
        (UnitsNet.Length.FromMillimeters(10), LineWidth.Width070), (UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(5))) { Source = Publication.Iso5457.At("4.2 to 4.5") };
    public static readonly SheetFrame JisZ8311 = new(
        UnitsNet.Length.FromMillimeters(20), new(UnitsNet.Length.FromMillimeters(10), (UnitsNet.Length.FromMillimeters(420), UnitsNet.Length.FromMillimeters(20))),
        LineWidth.Width050, LineWidth.Width050, ZoneGrid.JisZ8311, (UnitsNet.Length.FromMillimeters(5), LineWidth.Width050)) { Source = Publication.JisZ8311.At("6, 7 and 10") };
    public static readonly SheetFrame AsmeY14 = new(
        UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), LineGroup.Asme.Wide, LineGroup.Asme.Narrow, ZoneGrid.AsmeY14) { Source = Publication.AsmeY14Part1.At("Table 4-1 and 5.6") };
    public static readonly SheetFrame Ncs = new(
        UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), LineGroup.Ncs.ExtraWide, LineGroup.Ncs.Narrow, ZoneGrid.Ncs) { Source = Publication.Ncs.At("UDS 2.3, Sheet Layout") };

    [MethodShape]
    public static Fin<SheetFrame> Validated(
        UnitsNet.Length binding, SizeTable<UnitsNet.Length> border, LineWidth frameLine, LineWidth gridLine, Option<ZoneGrid> zones = default,
        Option<(UnitsNet.Length Reach, LineWidth Line)> centring = default, Option<(UnitsNet.Length Long, UnitsNet.Length Short)> trimming = default)
        => (binding.Cons(border.Value.Cons(border.Larger.Map(static row => row.Value)))
                + centring.Map(static mark => mark.Reach).ToSeq()
                + trimming.Map(static mark => Seq(mark.Long, mark.Short)).ToSeq().Flatten())
            .Map(static (length, index) => Fault.Unless(SheetBounds.Measured(length), DraftingReason.Range, length, index)).Traverse(static held => held).As()
            .Map(_ => new SheetFrame(binding, border, frameLine, gridLine, zones, centring, trimming));
}

public enum LabelAnchor {
    Center,
    Left,
    Right,
}

[Description("Text in the order it is read, placed by the middle of its height")]
public sealed record DrawingLabel(string Text, (UnitsNet.Length X, UnitsNet.Length Y) At, UnitsNet.Length Height, LabelAnchor Anchor) {
    [Description("The field of a title block whose value this is, for a host that keeps the value itself")]
    public Option<TitleField> Field { get; init; }
}

[Description("What a host draws, in lengths on paper. A fill is a tint or a hatch over closed outlines, where one inside another is a hole. A key names what the marks show, each with a sample on a legend's swatch")]
public sealed record DrawingMarks(
    Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Strokes = default,
    Seq<DrawingLabel> Labels = default,
    Seq<(HatchFill Fill, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Outlines)> Fills = default,
    Seq<(string Name, DrawingMarks Sample)> Key = default) {
    [Description("The same marks with each hatch as strokes, for a canvas that draws lines, text and tints alone")]
    public DrawingMarks Ruled() => this with {
        Strokes = Strokes + Fills.Bind(static area => area.Fill is HatchFill.Lined { Pen: var pen } lined
            ? lined.Lines(area.Outlines).Map(line => (
                Style: new StrokeStyle(LineType.Continuous, pen.IfNone(LineWidth.Width025)) { Rounded = line[0] == line[^1] }, Points: line)) : []),
        Fills = Fills.Filter(static area => area.Fill is not HatchFill.Lined),
    };

    [Description("The least box around lines, fills and text, a letter taken as seven tenths of its height. None where there is nothing")]
    public Option<SheetBounds> Bounds
        => (Strokes.Bind(static stroke => stroke.Points) + Fills.Bind(static area => area.Outlines.Flatten()) + Labels.Bind(static label => {
            UnitsNet.Length width = label.Height * label.Text.Length * 0.7m;
            UnitsNet.Length left = label.At.X - label.Anchor switch { LabelAnchor.Left => UnitsNet.Length.Zero, LabelAnchor.Center => width / 2, LabelAnchor.Right => width };
            return Seq((X: left, Y: label.At.Y - label.Height / 2), (X: left + width, Y: label.At.Y + label.Height / 2));
        })).Fold(Option<SheetBounds>.None, static (held, at) => Some(held.Match(
            Some: box => new SheetBounds(UnitMath.Min(box.Left, at.X), UnitMath.Min(box.Bottom, at.Y), UnitMath.Max(box.Right, at.X), UnitMath.Max(box.Top, at.Y)),
            None: () => new SheetBounds(at.X, at.Y, at.X, at.Y))));

    public DrawingMarks Moved(UnitsNet.Length x, UnitsNet.Length y) => Placed(at => (at.X + x, at.Y + y), identity);

    [Description("The same marks enlarged, as by the inverse of a drawing scale for their size in the model. Pens and hatches keep their size on paper")]
    public DrawingMarks Scaled(DrawingScale scale) => Placed(at => (scale.ToPaper(at.X), scale.ToPaper(at.Y)), scale.ToPaper);

    private DrawingMarks Placed(Func<(UnitsNet.Length X, UnitsNet.Length Y), (UnitsNet.Length X, UnitsNet.Length Y)> place, Func<UnitsNet.Length, UnitsNet.Length> size) => this with {
        Strokes = Strokes.Map(stroke => (stroke.Style, stroke.Points.Map(place).Strict())).Strict(),
        Labels = Labels.Map(label => label with { At = place(label.At), Height = size(label.Height) }).Strict(),
        Fills = Fills.Map(area => (area.Fill, area.Outlines.Map(line => line.Map(place).Strict()).Strict())).Strict(),
    };

    public static DrawingMarks operator +(DrawingMarks left, DrawingMarks right)
        => new(left.Strokes + right.Strokes, left.Labels + right.Labels, left.Fills + right.Fills, left.Key + right.Key);
}
