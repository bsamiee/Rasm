using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DraftingConvention {

    // --- [CONVENTIONS]

    private DraftingConvention(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default,
        TextOrientation textOrientation = TextOrientation.Aligned)
        => (Binding, Border, RowOrder, ColumnOrder, TopRightZonesUpTo, Centering, Lettering, Terminator, Revisions, TextOrientation, ZoneLetters, Divisions) =
            (binding, border, rowOrder, columnOrder, topRightZonesUpTo, centering, lettering, terminator, revisions, textOrientation, zoneLetters, divisions);

    public UnitsNet.Length Binding { get; }
    public UnitsNet.Length Border { get; }
    public LengthUnit Unit => Binding.Unit;
    public bool IsMetric
        => Unit is LengthUnit.Millimeter or LengthUnit.Centimeter or LengthUnit.Decimeter or LengthUnit.Meter
            or LengthUnit.Kilometer or LengthUnit.Micrometer or LengthUnit.Nanometer;
    public ListSortDirection RowOrder { get; }
    public ListSortDirection ColumnOrder { get; }
    public Option<UnitsNet.Length> TopRightZonesUpTo { get; }
    public Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> Centering { get; }
    public LetteringStandard Lettering { get; }
    public Terminator Terminator { get; }
    public RevisionAlphabet Revisions { get; }
    public TextOrientation TextOrientation { get; }
    public string ZoneLetters { get; }
    public Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> Divisions { get; }

    // --- [ZONING]

    public static readonly DraftingConvention Iso = new(
        UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), ListSortDirection.Descending, ListSortDirection.Ascending,
        LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, RevisionAlphabet.Iso.Symbols,
        static (side, _, _) => {
            UnitsNet.Length pitch = UnitsNet.Length.FromMillimeters(50);
            int half = (int)QuantityValue.Round(side / (pitch * 2), MidpointRounding.ToEven);
            return Stepped(side / 2, pitch, 1 - half, half - 1);
        },
        topRightZonesUpTo: UnitsNet.Length.FromMillimeters(210), centering: (Reach: UnitsNet.Length.FromMillimeters(10), TitleBlock: UnitsNet.Length.FromMillimeters(180)),
        textOrientation: TextOrientation.Aligned);
    public static readonly DraftingConvention Asme = new(
        UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), ListSortDirection.Ascending, ListSortDirection.Descending,
        LetteringStandard.AsmeY142, Terminator.ClosedArrow, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (side, _, _) => side > UnitsNet.Length.Zero
            && 2 * (int)QuantityValue.Round(side / UnitsNet.Length.FromInches(11), MidpointRounding.ToPositiveInfinity) is > 1 and var count
                ? Stepped(UnitsNet.Length.Zero, side / count, 1, count - 1)
                : [],
        textOrientation: TextOrientation.Unidirectional);
    public static readonly DraftingConvention Ncs = new(
        UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), ListSortDirection.Ascending, ListSortDirection.Ascending,
        LetteringStandard.AsmeY142, Terminator.Oblique, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (_, first, last) => {
            UnitsNet.Length pitch = UnitsNet.Length.FromInches(1.5m);
            return Stepped(first, pitch, 1, (int)QuantityValue.Round((last - first) / pitch, MidpointRounding.ToPositiveInfinity) - 1);
        },
        textOrientation: TextOrientation.Aligned);

    [MethodShape]
    public static Fin<DraftingConvention> Validated(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default,
        TextOrientation textOrientation = TextOrientation.Aligned) {
        Seq<string> duplicates = toSeq(zoneLetters.GroupBy(char.ToUpperInvariant).Where(static group => group.Skip(1).Any()).Select(static group => group.Key.ToString())).Strict();
        return (guard<Error>(
                    Measured(binding) && Measured(border) && topRightZonesUpTo.ForAll(Measured)
                        && centering.ForAll(static held => Measured(held.Reach) && Measured(held.TitleBlock)),
                    () => new DraftingReason.Margins(binding, border, topRightZonesUpTo, centering)).ToFin(),
                guard<Error>(Enum.IsDefined(rowOrder) && Enum.IsDefined(columnOrder) && Enum.IsDefined(textOrientation),
                    () => new DraftingReason.Unknown($"Invalid convention enum value ({rowOrder}, {columnOrder}, {textOrientation})")).ToFin(),
                guard<Error>(zoneLetters.Length > 0, static () => new DraftingReason.NoEntries(nameof(ZoneLetters))).ToFin(),
                guard<Error>(zoneLetters.All(char.IsLetter), () => new DraftingReason.ZoneAlphabet(zoneLetters)).ToFin(),
                guard<Error>(duplicates.IsEmpty, () => new DraftingReason.Repeated(duplicates)).ToFin())
            .Apply((_, _, _, _, _) => new DraftingConvention(
                binding, border, rowOrder, columnOrder, lettering, terminator, revisions, zoneLetters, divisions, topRightZonesUpTo, centering, textOrientation)).As();
    }

    private static Seq<UnitsNet.Length> Stepped(UnitsNet.Length origin, UnitsNet.Length pitch, int first, int last)
        => last >= first ? toSeq(Range(first, last - first + 1)).Map(step => origin + pitch * step) : [];

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
    internal static bool Positive(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length > UnitsNet.Length.Zero;
}

public closed partial class SheetSize {
    private SheetSize((UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) => (Sides, Convention) = (sides, convention);
    public abstract string Name { get; }
    public (UnitsNet.Length Short, UnitsNet.Length Long) Sides { get; }
    public DraftingConvention Convention { get; }
    public QuantityValue AspectRatio => Sides.Long / Sides.Short;
    public UnitsNet.Area Area => Sides.Short * Sides.Long;

    public Sheet Sheet(SheetOrientation orientation, Option<DraftingConvention> convention = default) => new(this, orientation, convention.IfNone(Convention));

    public static Seq<SheetSize> Series(DraftingConvention convention) => toSeq<SheetSize>(Standard.Items.Where(size => size.Convention == convention)).Strict();

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is SheetSize other && (Name, Sides, Convention).Equals((other.Name, other.Sides, other.Convention));
    public override int GetHashCode() => (Name, Sides, Convention).GetHashCode();

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Standard : SheetSize {

        // --- [ISO_5457]

        public static readonly Standard A0 = new("A0", (UnitsNet.Length.FromMillimeters(841), UnitsNet.Length.FromMillimeters(1189)), DraftingConvention.Iso);
        public static readonly Standard A1 = new("A1", (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(841)), DraftingConvention.Iso);
        public static readonly Standard A2 = new("A2", (UnitsNet.Length.FromMillimeters(420), UnitsNet.Length.FromMillimeters(594)), DraftingConvention.Iso);
        public static readonly Standard A3 = new("A3", (UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(420)), DraftingConvention.Iso);
        public static readonly Standard A4 = new("A4", (UnitsNet.Length.FromMillimeters(210), UnitsNet.Length.FromMillimeters(297)), DraftingConvention.Iso);

        // --- [ANSI]

        public static readonly Standard AnsiA = new("ANSI A", (UnitsNet.Length.FromInches(8.5m), UnitsNet.Length.FromInches(11)), DraftingConvention.Asme);
        public static readonly Standard AnsiB = new("ANSI B", (UnitsNet.Length.FromInches(11), UnitsNet.Length.FromInches(17)), DraftingConvention.Asme);
        public static readonly Standard AnsiC = new("ANSI C", (UnitsNet.Length.FromInches(17), UnitsNet.Length.FromInches(22)), DraftingConvention.Asme);
        public static readonly Standard AnsiD = new("ANSI D", (UnitsNet.Length.FromInches(22), UnitsNet.Length.FromInches(34)), DraftingConvention.Asme);
        public static readonly Standard AnsiE = new("ANSI E", (UnitsNet.Length.FromInches(34), UnitsNet.Length.FromInches(44)), DraftingConvention.Asme);

        // --- [ARCHITECTURAL]

        public static readonly Standard ArchA = new("ARCH A", (UnitsNet.Length.FromInches(9), UnitsNet.Length.FromInches(12)), DraftingConvention.Ncs);
        public static readonly Standard ArchB = new("ARCH B", (UnitsNet.Length.FromInches(12), UnitsNet.Length.FromInches(18)), DraftingConvention.Ncs);
        public static readonly Standard ArchC = new("ARCH C", (UnitsNet.Length.FromInches(18), UnitsNet.Length.FromInches(24)), DraftingConvention.Ncs);
        public static readonly Standard ArchD = new("ARCH D", (UnitsNet.Length.FromInches(24), UnitsNet.Length.FromInches(36)), DraftingConvention.Ncs);
        public static readonly Standard ArchE1 = new("ARCH E1", (UnitsNet.Length.FromInches(30), UnitsNet.Length.FromInches(42)), DraftingConvention.Ncs);
        public static readonly Standard ArchE = new("ARCH E", (UnitsNet.Length.FromInches(36), UnitsNet.Length.FromInches(48)), DraftingConvention.Ncs);

        // --- [DESIGNATION]

        public override string Name => Key;
    }

    public sealed class Custom : SheetSize {
        private Custom(string name, (UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) : base(sides, convention) => Name = name;
        public override string Name { get; }

        [MethodShape]
        public static Fin<Custom> Validated(string name, UnitsNet.Length width, UnitsNet.Length height, DraftingConvention convention) {
            string trimmed = name.Trim();
            return (guard<Error>(trimmed.Length > 0, () => new DraftingReason.Blank(name)).ToFin(),
                    guard<Error>(!Standard.TryGet(trimmed, out _), () => new DraftingReason.Repeated([trimmed])).ToFin(),
                    guard<Error>(DraftingConvention.Measured(width) && DraftingConvention.Measured(height)
                        && UnitMath.Min(width, height) > UnitMath.Max(convention.Binding + convention.Border, convention.Border * 2),
                        () => new DraftingReason.Extent(width, height, convention)).ToFin())
                .Apply((_, _, _) => new Custom(trimmed, width <= height ? (width, height) : (height, width), convention)).As();
        }
    }
}

[SmartEnum]
public sealed partial class SheetOrientation {
    public static readonly SheetOrientation Portrait = new(static size => size.Sides);
    public static readonly SheetOrientation Landscape = new(static size => (size.Sides.Long, size.Sides.Short));

    [UseDelegateFromConstructor]
    public partial (UnitsNet.Length Width, UnitsNet.Length Height) Extent(SheetSize size);
}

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
            .OrderBy(static candidate => candidate.Priority).Take(1))
            .Head.Map(static candidate => candidate.Size.Sheet(candidate.Orientation));
    }

    public static Option<(Sheet Sheet, DrawingScale Scale)> Fit(
        Seq<SheetSize> sizes, ScaleSeries series, UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default)
        => toSeq(Candidates(sizes, (modelWidth, modelHeight), margin)
            .Choose(candidate => series.Fit(candidate.Field, (modelWidth, modelHeight)).Map(scale => (candidate, scale)))
            .OrderByDescending(static fitted => fitted.scale)
            .ThenBy(static fitted => fitted.candidate.Priority).Take(1))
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
        => x >= Field.Left && x <= Field.Right && y >= Field.Bottom && y <= Field.Top ? Row(Zone(Rows, y)) + Column(Zone(Columns, x)) : None;

    public Option<(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top)> ZoneBounds(int row, int column)
        => row >= 0 && row < RowCount && column >= 0 && column < ColumnCount
            ? (column is 0 ? Field.Left : Columns[column - 1],
               row is 0 ? Field.Bottom : Rows[row - 1],
               column == Columns.Count ? Field.Right : Columns[column],
               row == Rows.Count ? Field.Top : Rows[row])
            : None;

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

    private static int Zone(Seq<UnitsNet.Length> divisions, UnitsNet.Length coordinate)
        => divisions.AsSpan().BinarySearch(coordinate) switch {
            < 0 and var insertion => ~insertion,
            var boundary => boundary + 1,
        };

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
        Seq<(string Text, UnitsNet.Length Center)> labels = span.Near.Cons(divisions).Zip(divisions.Add(span.Far))
            .Map((zone, index) => (label(index), (zone.First + zone.Second) / 2)).Strict();
        return (from band in AllEdges ? bands : bands.Take(1)
                let center = (band.Inner + band.Outer) / 2
                from mark in divisions.Map<FrameMark>(division => new FrameMark.Stroke(LineWeight.Wide, [at(division, band.Inner), at(division, band.Outer)]))
                    + labels.Map<FrameMark>(zone => new FrameMark.Label(zone.Text, at(zone.Center, center), Convention.Lettering.ZoneHeight))
                select mark)
            + bands.Choose(band => band.Reach.Map<FrameMark>(inward => new FrameMark.Stroke(
                LineWeight.ExtraWide, [at(edge / 2, band.Outer), at(edge / 2, band.Inner < band.Outer ? band.Inner - inward : band.Inner + inward)])));
    }
}
