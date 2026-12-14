using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DraftingConvention {
    private DraftingConvention(UnitsNet.Length binding, UnitsNet.Length border, bool rowsFromTop, bool columnsFromRight, LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions,
        string zoneLetters, Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions, Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default)
        => (Binding, Border, RowsFromTop, ColumnsFromRight, TopRightZonesUpTo, Centering, Lettering, Terminator, Revisions, ZoneLetters, Divisions) =
        (binding, border, rowsFromTop, columnsFromRight, topRightZonesUpTo, centering, lettering, terminator, revisions, zoneLetters, divisions);

    public UnitsNet.Length Binding { get; }
    public UnitsNet.Length Border { get; }
    public bool RowsFromTop { get; }
    public bool ColumnsFromRight { get; }
    public Option<UnitsNet.Length> TopRightZonesUpTo { get; }
    public Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> Centering { get; }
    public LetteringStandard Lettering { get; }
    public Terminator Terminator { get; }
    public RevisionAlphabet Revisions { get; }
    public string ZoneLetters { get; }
    public Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> Divisions { get; }

    private const string IsoZoneLetters = "ABCDEFGHJKLMNPQRSTUVWXYZ";
    private static readonly UnitsNet.Length s_isoPitch = UnitsNet.Length.FromMillimeters(50);
    private static readonly UnitsNet.Length s_asmePitch = UnitsNet.Length.FromInches(5.5m);
    private static readonly UnitsNet.Length s_ncsPitch = UnitsNet.Length.FromInches(1.5m);

    public static readonly DraftingConvention Iso = new(UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
        LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, IsoZoneLetters,
        static (side, _, _) => (int)QuantityValue.Round(side / s_isoPitch / 2, MidpointRounding.ToEven) switch { var half => Stepped(side / 2, s_isoPitch, 1 - half, half - 1) },
        topRightZonesUpTo: UnitsNet.Length.FromMillimeters(210), centering: (Reach: UnitsNet.Length.FromMillimeters(10), TitleBlock: UnitsNet.Length.FromMillimeters(180)));
    public static readonly DraftingConvention Asme = new(UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), rowsFromTop: false, columnsFromRight: true,
        LetteringStandard.AsmeY142, Terminator.ClosedArrow, RevisionAlphabet.Asme, IsoZoneLetters,
        static (side, _, _) => (2 * (int)QuantityValue.Round(side / s_asmePitch / 2, MidpointRounding.ToPositiveInfinity)) switch { var count => Stepped(UnitsNet.Length.Zero, side / count, 1, count - 1) });
    public static readonly DraftingConvention Ncs = new(UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), rowsFromTop: false, columnsFromRight: false,
        LetteringStandard.AsmeY142, Terminator.Oblique, RevisionAlphabet.Asme, IsoZoneLetters,
        static (_, first, last) => Stepped(first, s_ncsPitch, 1, (int)QuantityValue.Round((last - first) / s_ncsPitch, MidpointRounding.ToPositiveInfinity) - 1));

    public static Fin<DraftingConvention> Validated(UnitsNet.Length binding, UnitsNet.Length border, bool rowsFromTop, bool columnsFromRight, LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions,
        string zoneLetters, Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions, Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default)
        => (Fault.Unless(Seq(binding, border).ForAll(Measured) && topRightZonesUpTo.ForAll(Measured) && centering.ForAll(static held => Measured(held.Reach) && Measured(held.TitleBlock)),
                DraftingReason.Measure, (binding, border, topRightZonesUpTo, centering)),
         Fault.Unless(zoneLetters.Length > 0 && toHashSet(zoneLetters).Count == zoneLetters.Length, DraftingReason.Repeated, zoneLetters))
            .Apply((_, _) => new DraftingConvention(binding, border, rowsFromTop, columnsFromRight, lettering, terminator, revisions, zoneLetters, divisions, topRightZonesUpTo, centering)).As();

    private static Seq<UnitsNet.Length> Stepped(UnitsNet.Length origin, UnitsNet.Length pitch, int first, int last)
        => toSeq(Enumerable.Range(first, int.Max(0, last - first + 1))).Map(step => origin + (pitch * step)).Strict();

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length >= UnitsNet.Length.Zero;
}

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial class SheetSize {
    private SheetSize((UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) => (Sides, Convention) = (sides, convention);
    public abstract string Name { get; }
    public (UnitsNet.Length Short, UnitsNet.Length Long) Sides { get; }
    public DraftingConvention Convention { get; }

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is SheetSize other && (Name, Sides, Convention).Equals((other.Name, other.Sides, other.Convention));
    public override int GetHashCode() => (Name, Sides, Convention).GetHashCode();

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Standard : SheetSize {
        public static readonly Standard A0 = new("A0", (UnitsNet.Length.FromMillimeters(841), UnitsNet.Length.FromMillimeters(1189)), DraftingConvention.Iso);
        public static readonly Standard A1 = new("A1", (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(841)), DraftingConvention.Iso);
        public static readonly Standard A2 = new("A2", (UnitsNet.Length.FromMillimeters(420), UnitsNet.Length.FromMillimeters(594)), DraftingConvention.Iso);
        public static readonly Standard A3 = new("A3", (UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(420)), DraftingConvention.Iso);
        public static readonly Standard A4 = new("A4", (UnitsNet.Length.FromMillimeters(210), UnitsNet.Length.FromMillimeters(297)), DraftingConvention.Iso);
        public static readonly Standard AnsiA = new("ANSI A", (UnitsNet.Length.FromInches(8.5m), UnitsNet.Length.FromInches(11)), DraftingConvention.Asme);
        public static readonly Standard AnsiB = new("ANSI B", (UnitsNet.Length.FromInches(11), UnitsNet.Length.FromInches(17)), DraftingConvention.Asme);
        public static readonly Standard AnsiC = new("ANSI C", (UnitsNet.Length.FromInches(17), UnitsNet.Length.FromInches(22)), DraftingConvention.Asme);
        public static readonly Standard AnsiD = new("ANSI D", (UnitsNet.Length.FromInches(22), UnitsNet.Length.FromInches(34)), DraftingConvention.Asme);
        public static readonly Standard AnsiE = new("ANSI E", (UnitsNet.Length.FromInches(34), UnitsNet.Length.FromInches(44)), DraftingConvention.Asme);
        public static readonly Standard ArchA = new("ARCH A", (UnitsNet.Length.FromInches(9), UnitsNet.Length.FromInches(12)), DraftingConvention.Ncs);
        public static readonly Standard ArchB = new("ARCH B", (UnitsNet.Length.FromInches(12), UnitsNet.Length.FromInches(18)), DraftingConvention.Ncs);
        public static readonly Standard ArchC = new("ARCH C", (UnitsNet.Length.FromInches(18), UnitsNet.Length.FromInches(24)), DraftingConvention.Ncs);
        public static readonly Standard ArchD = new("ARCH D", (UnitsNet.Length.FromInches(24), UnitsNet.Length.FromInches(36)), DraftingConvention.Ncs);
        public static readonly Standard ArchE1 = new("ARCH E1", (UnitsNet.Length.FromInches(30), UnitsNet.Length.FromInches(42)), DraftingConvention.Ncs);
        public static readonly Standard ArchE = new("ARCH E", (UnitsNet.Length.FromInches(36), UnitsNet.Length.FromInches(48)), DraftingConvention.Ncs);

        public override string Name => Key;
    }

    public sealed class Custom : SheetSize {
        private Custom(string name, (UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) : base(sides, convention) => Name = name;
        public override string Name { get; }

        public static Fin<Custom> Validated(string name, UnitsNet.Length width, UnitsNet.Length height, DraftingConvention convention)
            => name.Trim() switch {
                var trimmed => (Fault.Unless(trimmed.Length > 0, DraftingReason.Blank, name),
                     Fault.Unless(!Standard.TryGet(trimmed, out _), DraftingReason.Repeated, name),
                     Fault.Unless(
                         DraftingConvention.Measured(width) && DraftingConvention.Measured(height)
                         && UnitMath.Min(width, height) > UnitMath.Max(convention.Binding + convention.Border, convention.Border * 2),
                         DraftingReason.Measure,
                         (width, height)))
                    .Apply((_, _, _) => new Custom(trimmed, width <= height ? (width, height) : (height, width), convention)).As(),
            };
    }
}

[SmartEnum]
public sealed partial class SheetOrientation {
    public static readonly SheetOrientation Portrait = new(static size => size.Sides);
    public static readonly SheetOrientation Landscape = new(static size => (size.Sides.Long, size.Sides.Short));

    [UseDelegateFromConstructor]
    public partial (UnitsNet.Length Width, UnitsNet.Length Height) Extent(SheetSize size);
}

public sealed record PaperRectangle(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top);

public sealed record ZoneGrid(Seq<UnitsNet.Length> Columns, Seq<UnitsNet.Length> Rows, DraftingConvention Convention, bool AllEdges) {
    public string Column(int index) => (Convention.ColumnsFromRight ? Columns.Count + 1 - index : index + 1).ToString(CultureInfo.InvariantCulture);
    public string Row(int index) => (Convention.ZoneLetters, Convention.RowsFromTop ? Rows.Count - index : index) switch { var (letters, row) => new(letters[row % letters.Length], (row / letters.Length) + 1) };
}

[RegularUnion]
public abstract partial record FrameMark {
    public sealed record Stroke(LineWeight Weight, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points) : FrameMark;

    public sealed record Label(string Text, (UnitsNet.Length X, UnitsNet.Length Y) Center, UnitsNet.Length Height) : FrameMark;
}

public sealed record Sheet(SheetSize Size, SheetOrientation Orientation, DraftingConvention Convention) {

    // --- [GEOMETRY]

    private Sheet(Sheet original) => (Size, Orientation, Convention) = (original.Size, original.Orientation, original.Convention);

    public (UnitsNet.Length Width, UnitsNet.Length Height) Extent => Orientation.Extent(Size);

    public PaperRectangle Field => Drawn.Field;
    public ZoneGrid Zones => Drawn.Zones;

    private Drawing Drawn
        => field ??= Extent switch {
            var (width, height) => (Left: UnitMath.Min(Convention.Binding, width), Bottom: UnitMath.Min(Convention.Border, height)) switch {
                var (left, bottom) => new(
                    new(left, bottom, UnitMath.Max(left, width - Convention.Border), UnitMath.Max(bottom, height - Convention.Border)),
                    drawing => new(
                        Convention.Divisions(width, drawing.Left, drawing.Right), Convention.Divisions(height, drawing.Bottom, drawing.Top), Convention,
                        Convention.TopRightZonesUpTo.ForAll(limit => Size.Sides.Short > limit))),
            },
        };

    public bool Equals([NotNullWhen(true)] Sheet? other) => other is not null && (Size, Orientation, Convention).Equals((other.Size, other.Orientation, other.Convention));
    public override int GetHashCode() => (Size, Orientation, Convention).GetHashCode();

    // --- [FRAME]

    public Seq<FrameMark> Frame {
        get {
            ((UnitsNet.Length width, UnitsNet.Length height), PaperRectangle paper, ZoneGrid zones, UnitsNet.Length letter) = (Extent, Field, Zones, Convention.Lettering.ZoneHeight);
            Option<UnitsNet.Length> reach = Convention.Centering.Map(static centering => centering.Reach);
            Option<UnitsNet.Length> blocked = Convention.Centering.Map(centering => width / 2 < paper.Right - centering.TitleBlock ? centering.Reach : UnitsNet.Length.Zero);
            return Seq<FrameMark>(new FrameMark.Stroke(LineWeight.ExtraWide, [(paper.Left, paper.Bottom), (paper.Right, paper.Bottom), (paper.Right, paper.Top), (paper.Left, paper.Top), (paper.Left, paper.Bottom)]))
                + Edges(zones.Columns, (paper.Left, paper.Right), width, letter, zones.Column, static (along, across) => (along, across),
                    [(paper.Top, height, true, reach), (paper.Bottom, UnitsNet.Length.Zero, zones.AllEdges, blocked)])
                + Edges(zones.Rows, (paper.Bottom, paper.Top), height, letter, zones.Row, static (along, across) => (across, along),
                    [(paper.Right, width, true, reach), (paper.Left, UnitsNet.Length.Zero, zones.AllEdges, reach)]);
        }
    }

    private static Seq<FrameMark> Edges(
        Seq<UnitsNet.Length> divisions, (UnitsNet.Length Near, UnitsNet.Length Far) span, UnitsNet.Length edge, UnitsNet.Length letter, Func<int, string> label, Func<UnitsNet.Length, UnitsNet.Length, (UnitsNet.Length X, UnitsNet.Length Y)> at,
        Seq<(UnitsNet.Length Inner, UnitsNet.Length Outer, bool Zoned, Option<UnitsNet.Length> Reach)> bands)
        => (from band in bands
            where band.Zoned
            from mark in divisions.Map(division => (FrameMark)new FrameMark.Stroke(LineWeight.Wide, [at(division, band.Inner), at(division, band.Outer)]))
                + span.Near.Cons(divisions).Zip(divisions.Add(span.Far)).Map((zone, index) =>
                    (FrameMark)new FrameMark.Label(label(index), at((zone.First + zone.Second) / 2, (band.Inner + band.Outer) / 2), letter))
            select mark)
        + (from band in bands
           from inward in band.Reach.ToSeq()
           select (FrameMark)new FrameMark.Stroke(LineWeight.ExtraWide, [at(edge / 2, band.Outer), at(edge / 2, band.Inner < band.Outer ? band.Inner - inward : band.Inner + inward)]));

    // --- [LOOKUP]

    public Option<string> Locate(UnitsNet.Length x, UnitsNet.Length y)
        => from row in Drawn.Rows.Zone(y.Meters)
           from column in Drawn.Columns.Zone(x.Meters)
           select Zones.Row(row) + Zones.Column(column);

    public static Option<Sheet> Match(Seq<SheetSize> sizes, UnitsNet.Length width, UnitsNet.Length height, UnitsNet.Length tolerance)
        => (from size in sizes
            from orientation in toSeq(SheetOrientation.Items)
            let extent = orientation.Extent(size)
            where extent.Width.Equals(width, tolerance) && extent.Height.Equals(height, tolerance)
            select new Sheet(size, orientation, size.Convention)).Head;

    private sealed class Drawing {
        internal Drawing(PaperRectangle field, Func<PaperRectangle, ZoneGrid> zones) {
            (Field, Zones) = (field, zones(field));
            (Columns, Rows) = (new(field.Left, field.Right, Zones.Columns), new(field.Bottom, field.Top, Zones.Rows));
        }

        internal PaperRectangle Field { get; }
        internal ZoneGrid Zones { get; }
        internal Axis Columns { get; }
        internal Axis Rows { get; }
    }

    private sealed class Axis(UnitsNet.Length near, UnitsNet.Length far, Seq<UnitsNet.Length> divisions) {
        private readonly (QuantityValue Near, QuantityValue Far) _span = (near.Meters, far.Meters);
        private readonly ImmutableArray<QuantityValue> _divisions = [.. divisions.Map(static division => division.Meters).AsEnumerable().Order()];

        internal Option<int> Zone(QuantityValue at) => at >= _span.Near && at <= _span.Far ? Some(Passed(_divisions.AsSpan(), at)) : None;

        private static int Passed(ReadOnlySpan<QuantityValue> divisions, QuantityValue at)
            => (divisions.Length / 2) switch {
                _ when divisions.IsEmpty => 0,
                var middle when divisions[middle] <= at => middle + 1 + Passed(divisions[(middle + 1)..], at),
                var middle => Passed(divisions[..middle], at),
            };
    }
}
