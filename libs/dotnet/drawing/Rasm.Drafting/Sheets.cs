using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DraftingConvention {

    // --- [CONVENTIONS]

    private DraftingConvention(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default)
        => (Binding, Border, RowOrder, ColumnOrder, TopRightZonesUpTo, Centering, Lettering, Terminator, Revisions, ZoneLetters, Divisions) =
            (binding, border, rowOrder, columnOrder, topRightZonesUpTo, centering, lettering, terminator, revisions, zoneLetters, divisions);

    public UnitsNet.Length Binding { get; }
    public UnitsNet.Length Border { get; }
    public ListSortDirection RowOrder { get; }
    public ListSortDirection ColumnOrder { get; }
    public Option<UnitsNet.Length> TopRightZonesUpTo { get; }
    public Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> Centering { get; }
    public LetteringStandard Lettering { get; }
    public Terminator Terminator { get; }
    public RevisionAlphabet Revisions { get; }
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
        topRightZonesUpTo: UnitsNet.Length.FromMillimeters(210), centering: (Reach: UnitsNet.Length.FromMillimeters(10), TitleBlock: UnitsNet.Length.FromMillimeters(180)));
    public static readonly DraftingConvention Asme = new(
        UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), ListSortDirection.Ascending, ListSortDirection.Descending,
        LetteringStandard.AsmeY142, Terminator.ClosedArrow, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (side, _, _) => {
            int count = 2 * (int)QuantityValue.Round(side / UnitsNet.Length.FromInches(11), MidpointRounding.ToPositiveInfinity);
            return Stepped(UnitsNet.Length.Zero, side / count, 1, count - 1);
        });
    public static readonly DraftingConvention Ncs = new(
        UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), ListSortDirection.Ascending, ListSortDirection.Ascending,
        LetteringStandard.AsmeY142, Terminator.Oblique, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (_, first, last) => {
            UnitsNet.Length pitch = UnitsNet.Length.FromInches(1.5m);
            return Stepped(first, pitch, 1, (int)QuantityValue.Round((last - first) / pitch, MidpointRounding.ToPositiveInfinity) - 1);
        });

    [MethodShape]
    public static Fin<DraftingConvention> Validated(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default)
        => (guard<Error>(
                Measured(binding) && Measured(border) && topRightZonesUpTo.ForAll(Measured)
                    && centering.ForAll(static held => Measured(held.Reach) && Measured(held.TitleBlock)),
                () => new DraftingReason.Margins(binding, border, topRightZonesUpTo, centering)).ToFin(),
            guard<Error>(Enum.IsDefined(rowOrder) && Enum.IsDefined(columnOrder),
                () => new DraftingReason.Unknown($"Invalid zone sort order ({rowOrder}, {columnOrder})")).ToFin(),
            guard<Error>(zoneLetters.Length > 0, static () => new DraftingReason.NoEntries(nameof(ZoneLetters))).ToFin(),
            guard<Error>(zoneLetters.ToHashSet().Count == zoneLetters.Length,
                () => new DraftingReason.Repeated(toSeq(zoneLetters).Map(static symbol => symbol.ToString()))).ToFin())
            .Apply((_, _, _, _) => new DraftingConvention(
                binding, border, rowOrder, columnOrder, lettering, terminator, revisions, zoneLetters, divisions, topRightZonesUpTo, centering)).As();

    private static Seq<UnitsNet.Length> Stepped(UnitsNet.Length origin, UnitsNet.Length pitch, int first, int last)
        => toSeq(Range(first, int.Max(0, last - first + 1))).Map(step => origin + pitch * step);

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
}

public closed partial class SheetSize {
    private SheetSize((UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) => (Sides, Convention) = (sides, convention);
    public abstract string Name { get; }
    public (UnitsNet.Length Short, UnitsNet.Length Long) Sides { get; }
    public DraftingConvention Convention { get; }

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
        UnitsNet.Length left = UnitMath.Min(convention.Binding, Extent.Width);
        UnitsNet.Length bottom = UnitMath.Min(convention.Border, Extent.Height);
        Field = (left, bottom, UnitMath.Max(left, Extent.Width - convention.Border), UnitMath.Max(bottom, Extent.Height - convention.Border));
        Columns = Divisions(Extent.Width, Field.Left, Field.Right);
        Rows = Divisions(Extent.Height, Field.Bottom, Field.Top);
        AllEdges = convention.TopRightZonesUpTo.ForAll(limit => size.Sides.Short > limit);
    }

    public SheetSize Size { get; }
    public SheetOrientation Orientation { get; }
    public DraftingConvention Convention { get; }
    public (UnitsNet.Length Width, UnitsNet.Length Height) Extent { get; }
    public (UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) Field { get; }

    public static Option<Sheet> Match(Seq<SheetSize> sizes, UnitsNet.Length width, UnitsNet.Length height, UnitsNet.Length tolerance)
        => (from size in sizes
            from orientation in toSeq(SheetOrientation.Items)
            let extent = orientation.Extent(size)
            where extent.Width.Equals(width, tolerance) && extent.Height.Equals(height, tolerance)
            select new Sheet(size, orientation, size.Convention)).Head;

    // --- [ZONES]

    public Seq<UnitsNet.Length> Columns { get; }
    public Seq<UnitsNet.Length> Rows { get; }
    public bool AllEdges { get; }

    public string Column(int index) => (Ordered(Convention.ColumnOrder, Columns.Count, index) + 1).ToString(CultureInfo.InvariantCulture);

    public string Row(int index) {
        (int cycle, int letter) = int.DivRem(Ordered(Convention.RowOrder, Rows.Count, index), Convention.ZoneLetters.Length);
        return new(Convention.ZoneLetters[letter], cycle + 1);
    }

    public Option<string> Locate(UnitsNet.Length x, UnitsNet.Length y)
        => x >= Field.Left && x <= Field.Right && y >= Field.Bottom && y <= Field.Top ? Row(Zone(Rows, y)) + Column(Zone(Columns, x)) : None;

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
