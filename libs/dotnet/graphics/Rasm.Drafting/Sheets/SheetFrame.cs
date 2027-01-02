using System.ComponentModel;
using System.Numerics;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Unicode;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SizeTable<T>(T Value, params Seq<(UnitsNet.Length ShortSideAbove, T Value)> Larger) {
    internal Seq<T> Values => Value.Cons(Larger.Map(static row => row.Value));
    public T At(SheetSize size) => Larger.FindBack(row => size.Sides.Short > row.ShortSideAbove).Map(static row => row.Value).IfNone(Value);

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

    internal static Complex Millimeters((UnitsNet.Length X, UnitsNet.Length Y) at) => new(at.X.Millimeters.ToDouble(), at.Y.Millimeters.ToDouble());
    internal static (UnitsNet.Length X, UnitsNet.Length Y) OnPaper(Complex at) => (UnitsNet.Length.FromMillimeters(at.Real), UnitsNet.Length.FromMillimeters(at.Imaginary));

    internal static Seq<(Complex From, Complex To)> Sides(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> outline) {
        Seq<Complex> corners = outline.Map(Millimeters).Strict();
        return corners.Zip(corners.Tail + corners.Head.ToSeq()).Filter(static side => side.First != side.Second).Strict();
    }

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
    internal static bool Positive(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length > UnitsNet.Length.Zero;

    internal static Fin<Seq<Unit>> Dimensions(Seq<UnitsNet.Length> lengths, Func<UnitsNet.Length, bool> accepts)
        => lengths.Map((length, index) => Fault.Unless(accepts(length), DraftingReason.Range, length, index)).Traverse(identity).As();
}

public enum ZoneDivision {
    Centered,
    Even,
    Modular,
}

public sealed record ZoneGrid {
    public static readonly ZoneGrid Iso5457 = new(
        ZoneDivision.Centered, UnitsNet.Length.FromMillimeters(50), RevisionScheme.Iso7200.Letters, ListSortDirection.Descending, ListSortDirection.Ascending,
        UnitsNet.Length.FromMillimeters(3.5m), new(Value: false, (SheetSize.A4.Sides.Short, true))) { Source = Publication.Iso5457.At("4.4") };

    public static readonly ZoneGrid JisZ8311 = new(
        ZoneDivision.Even, UnitsNet.Length.FromMillimeters(75), RevisionScheme.Iso7200.Letters, ListSortDirection.Descending, ListSortDirection.Ascending,
        UnitsNet.Length.FromMillimeters(3.5m), allEdges: true) { Source = Publication.JisZ8311.At("10") };

    public static readonly ZoneGrid AsmeY14 = new(
        ZoneDivision.Even, UnitsNet.Length.FromInches(5.5m), RevisionScheme.Iso7200.Letters, ListSortDirection.Ascending, ListSortDirection.Descending,
        UnitsNet.Length.FromInches(0.24m), allEdges: true) { Source = Publication.AsmeY14Part1.At("5.5 and Table 4-1") };

    public static readonly ZoneGrid Ncs = new(
        ZoneDivision.Modular, UnitsNet.Length.FromInches(1.5m), RevisionScheme.Iso7200.Letters, ListSortDirection.Ascending, ListSortDirection.Ascending,
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(7, 32)), allEdges: true) { Source = Publication.Ncs.At("UDS 2.3, Drawing Area Coordinate System") };

    public ZoneDivision Division { get; }
    public UnitsNet.Length Size { get; }
    public string Letters { get; }
    public ListSortDirection Rows { get; }
    public ListSortDirection Columns { get; }
    public UnitsNet.Length TextHeight { get; }
    public SizeTable<bool> AllEdges { get; }
    public Option<Clause> Source { get; private init; }

    private ZoneGrid(ZoneDivision division, UnitsNet.Length size, string letters, ListSortDirection rows, ListSortDirection columns, UnitsNet.Length textHeight, SizeTable<bool> allEdges)
        => (Division, Size, Letters, Rows, Columns, TextHeight, AllEdges) = (division, size, letters, rows, columns, textHeight, allEdges);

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
    public static readonly SheetFrame Iso5457 = new(
        UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), LineWidth.Width070, LineWidth.Width035, ZoneGrid.Iso5457,
        (UnitsNet.Length.FromMillimeters(10), LineWidth.Width070), (UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(5))) { Source = Publication.Iso5457.At("4.2 to 4.5") };

    public static readonly SheetFrame JisZ8311 = new(
        UnitsNet.Length.FromMillimeters(20), new(UnitsNet.Length.FromMillimeters(10), (SheetSize.A2.Sides.Short, UnitsNet.Length.FromMillimeters(20))),
        LineWidth.Width050, LineWidth.Width050, ZoneGrid.JisZ8311, (UnitsNet.Length.FromMillimeters(5), LineWidth.Width050)) { Source = Publication.JisZ8311.At("6, 7 and 10") };

    public static readonly SheetFrame AsmeY14 = new(
        UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), LineGroup.Asme.Wide, LineGroup.Asme.Narrow, ZoneGrid.AsmeY14) { Source = Publication.AsmeY14Part1.At("Table 4-1 and 5.6") };

    public static readonly SheetFrame Ncs = new(
        UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), LineGroup.Ncs.ExtraWide, LineGroup.Ncs.Narrow, ZoneGrid.Ncs) { Source = Publication.Ncs.At("UDS 2.3, Sheet Layout") };

    public UnitsNet.Length Binding { get; }
    public SizeTable<UnitsNet.Length> Border { get; }
    public LineWidth FrameLine { get; }
    public LineWidth GridLine { get; }
    public Option<ZoneGrid> Zones { get; }
    public Option<(UnitsNet.Length Reach, LineWidth Line)> Centring { get; }
    public Option<(UnitsNet.Length Long, UnitsNet.Length Short)> Trimming { get; }
    public Option<Clause> Source { get; private init; }

    private SheetFrame(UnitsNet.Length binding, SizeTable<UnitsNet.Length> border, LineWidth frameLine, LineWidth gridLine, Option<ZoneGrid> zones = default,
        Option<(UnitsNet.Length Reach, LineWidth Line)> centring = default, Option<(UnitsNet.Length Long, UnitsNet.Length Short)> trimming = default)
        => (Binding, Border, FrameLine, GridLine, Zones, Centring, Trimming) = (binding, border, frameLine, gridLine, zones, centring, trimming);

    [MethodShape]
    public static Fin<SheetFrame> Validated(
        UnitsNet.Length binding, SizeTable<UnitsNet.Length> border, LineWidth frameLine, LineWidth gridLine, Option<ZoneGrid> zones = default,
        Option<(UnitsNet.Length Reach, LineWidth Line)> centring = default, Option<(UnitsNet.Length Long, UnitsNet.Length Short)> trimming = default)
        => SheetBounds.Dimensions(binding.Cons(border.Values) + centring.Map(static mark => mark.Reach).ToSeq()
                + trimming.ToSeq().Bind(static mark => Seq(mark.Long, mark.Short)), SheetBounds.Measured)
            .Map(_ => new SheetFrame(binding, border, frameLine, gridLine, zones, centring, trimming));
}

public enum LabelAnchor {
    Center,
    Left,
    Right,
}

public sealed record DrawingLabel(string Text, (UnitsNet.Length X, UnitsNet.Length Y) At, UnitsNet.Length Height, LabelAnchor Anchor) {
    public Option<TitleField> Field { get; init; }
    public Angle Angle { get; init; } = Angle.Zero;
    public Option<UnitsNet.Length> Width { get; init; }

    internal UnitsNet.Length Advance => Width.Filter(SheetBounds.Positive).IfNone(() => Height * (TextBoundaries.Graphemes(Text).Count - 1) * 0.7m);
}

public sealed record DrawingMarks(
    Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Strokes = default,
    Seq<DrawingLabel> Labels = default,
    Seq<(HatchFill Fill, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Outlines)> Fills = default,
    Seq<(string Name, DrawingMarks Sample)> Key = default) : Monoid<DrawingMarks> {
    public static DrawingMarks Empty { get; } = new();

    public Option<SheetBounds> Bounds => Measured(static label => label.Advance);

    public DrawingMarks Ruled(Option<LineWidth> fallback = default) => this with {
        Strokes = Strokes + Fills.Bind(area => area.Fill is HatchFill.Lined { Pen: var pen } lined
            ? lined.Lines(area.Outlines).Map(line => (
                Style: new StrokeStyle(LineType.Continuous, (pen || fallback).IfNone(LineWidth.Width025)) { Rounded = line[0] == line[^1] }, Points: line)) : []),
        Fills = Fills.Filter(static area => area.Fill is not HatchFill.Lined),
    };

    public Option<SheetBounds> Measured(Func<DrawingLabel, UnitsNet.Length> advance) {
        Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points = Strokes.Bind(static stroke => stroke.Points) + Fills.Bind(static area => area.Outlines.Flatten()) + Labels.Bind(label => {
            UnitsNet.Length width = advance(label);
            UnitsNet.Length left = label.Anchor switch { LabelAnchor.Left => UnitsNet.Length.Zero, LabelAnchor.Center => -width / 2, LabelAnchor.Right => -width };
            (double sine, double cosine) = double.SinCosPi(label.Angle.Degrees.ToDouble() / 180d);
            return from x in Seq(left, left + width)
                   from y in Seq(-label.Height / 2, label.Height / 2)
                   select (X: label.At.X + x * cosine - y * sine, Y: label.At.Y + x * sine + y * cosine);
        });
        return points.Head.Map(first => points.Tail.Fold((Left: first.X, Bottom: first.Y, Right: first.X, Top: first.Y), static (box, at) =>
            (UnitMath.Min(box.Left, at.X), UnitMath.Min(box.Bottom, at.Y), UnitMath.Max(box.Right, at.X), UnitMath.Max(box.Top, at.Y))))
            .Map(static box => new SheetBounds(box.Left, box.Bottom, box.Right, box.Top));
    }

    public DrawingMarks Moved(UnitsNet.Length x, UnitsNet.Length y) => Placed(at => (at.X + x, at.Y + y), identity);
    public DrawingMarks Scaled(DrawingScale scale) => Placed(at => (scale.ToPaper(at.X), scale.ToPaper(at.Y)), scale.ToPaper);

    private DrawingMarks Placed(Func<(UnitsNet.Length X, UnitsNet.Length Y), (UnitsNet.Length X, UnitsNet.Length Y)> place, Func<UnitsNet.Length, UnitsNet.Length> size) => this with {
        Strokes = Strokes.Map(stroke => (stroke.Style, stroke.Points.Map(place).Strict())).Strict(),
        Labels = Labels.Map(label => label with { At = place(label.At), Height = size(label.Height), Width = label.Width.Map(size) }).Strict(),
        Fills = Fills.Map(area => (area.Fill, area.Outlines.Map(line => line.Map(place).Strict()).Strict())).Strict(),
    };

    DrawingMarks Semigroup<DrawingMarks>.Combine(DrawingMarks rhs) => this + rhs;

    public static DrawingMarks operator +(DrawingMarks left, DrawingMarks right)
        => new(left.Strokes + right.Strokes, left.Labels + right.Labels, left.Fills + right.Fills, left.Key + right.Key);
}
