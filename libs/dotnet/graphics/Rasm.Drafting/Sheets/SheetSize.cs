using System.Diagnostics.CodeAnalysis;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SheetSeries {
    public static readonly SheetSeries IsoA = new(Publication.Iso5457.At("Table 1"));
    public static readonly SheetSeries Ansi = new(Publication.AsmeY14Part1.At("Table 4-1"));
    public static readonly SheetSeries Architectural = new(Publication.Ncs.At("UDS 2.2"));

    public Clause Source { get; }
}

public closed partial class SheetSize {
    private SheetSize((UnitsNet.Length Short, UnitsNet.Length Long) sides) => Sides = sides;

    public abstract string Name { get; }
    public abstract DraftingConvention Convention { get; }
    public (UnitsNet.Length Short, UnitsNet.Length Long) Sides { get; }
    public QuantityValue AspectRatio => Sides.Long / Sides.Short;
    public UnitsNet.Area Area => Sides.Short * Sides.Long;

    public static Seq<SheetSize> In(SheetSeries series) => toSeq<SheetSize>(Standard.Items.Where(size => size.Series == series)).Strict();

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is SheetSize other && (Name, Sides, Convention).Equals((other.Name, other.Sides, other.Convention));
    public override int GetHashCode() => (Name, Sides).GetHashCode();

    [SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
    public sealed partial class Standard : SheetSize {
        public override string Name => Key;
        public SheetSeries Series { get; }
        public override DraftingConvention Convention => Series.Map(isoA: DraftingConvention.Iso, ansi: DraftingConvention.Asme, architectural: DraftingConvention.Ncs);

        // --- [ISO_A]

        public static readonly Standard A0 = new("A0", SheetSeries.IsoA, Millimeters(841, 1189));
        public static readonly Standard A1 = new("A1", SheetSeries.IsoA, Millimeters(594, 841));
        public static readonly Standard A2 = new("A2", SheetSeries.IsoA, Millimeters(420, 594));
        public static readonly Standard A3 = new("A3", SheetSeries.IsoA, Millimeters(297, 420));
        public static readonly Standard A4 = new("A4", SheetSeries.IsoA, Millimeters(210, 297));

        // --- [ANSI]

        public static readonly Standard AnsiA = new("ANSI A", SheetSeries.Ansi, Inches(8.5m, 11));
        public static readonly Standard AnsiB = new("ANSI B", SheetSeries.Ansi, Inches(11, 17));
        public static readonly Standard AnsiC = new("ANSI C", SheetSeries.Ansi, Inches(17, 22));
        public static readonly Standard AnsiD = new("ANSI D", SheetSeries.Ansi, Inches(22, 34));
        public static readonly Standard AnsiE = new("ANSI E", SheetSeries.Ansi, Inches(34, 44));
        public static readonly Standard AnsiF = new("ANSI F", SheetSeries.Ansi, Inches(28, 40));

        // --- [ARCHITECTURAL]

        public static readonly Standard ArchA = new("ARCH A", SheetSeries.Architectural, Inches(9, 12));
        public static readonly Standard ArchB = new("ARCH B", SheetSeries.Architectural, Inches(12, 18));
        public static readonly Standard ArchC = new("ARCH C", SheetSeries.Architectural, Inches(18, 24));
        public static readonly Standard ArchD = new("ARCH D", SheetSeries.Architectural, Inches(24, 36));
        public static readonly Standard ArchE1 = new("ARCH E1", SheetSeries.Architectural, Inches(30, 42));
        public static readonly Standard ArchE = new("ARCH E", SheetSeries.Architectural, Inches(36, 48));

        private static (UnitsNet.Length Short, UnitsNet.Length Long) Millimeters(int shorter, int longer) => (UnitsNet.Length.FromMillimeters(shorter), UnitsNet.Length.FromMillimeters(longer));
        private static (UnitsNet.Length Short, UnitsNet.Length Long) Inches(decimal shorter, decimal longer) => (UnitsNet.Length.FromInches(shorter), UnitsNet.Length.FromInches(longer));
    }

    public sealed class Custom : SheetSize {
        private Custom(string name, (UnitsNet.Length Short, UnitsNet.Length Long) sides, DraftingConvention convention) : base(sides) => (Name, Convention) = (name, convention);

        public override string Name { get; }
        public override DraftingConvention Convention { get; }

        [MethodShape]
        public static Fin<Custom> Validated(string name, UnitsNet.Length width, UnitsNet.Length height, DraftingConvention convention) {
            Custom candidate = new(name.Trim(), width <= height ? (width, height) : (height, width), convention);
            UnitsNet.Length border = convention.Frame.Border.At(candidate);
            return (Fault.Unless(candidate.Name.Length > 0, DraftingReason.Blank, nameof(Name)),
                    Fault.Unless(!Standard.TryGet(candidate.Name, out _), DraftingReason.Repeated, candidate.Name),
                    Fault.Unless(SheetBounds.Measured(width) && SheetBounds.Measured(height)
                        && candidate.Sides.Short > UnitMath.Max(convention.Frame.Binding + border, border * 2), DraftingReason.Range, (width, height)))
                .Apply((_, _, _) => candidate).As();
        }

        public static Fin<Custom> Elongated(Standard narrow, Standard wide)
            => Fault.Unless(narrow.Series == SheetSeries.IsoA && wide.Series == SheetSeries.IsoA && wide.Sides.Long > narrow.Sides.Long, DraftingReason.Order, (narrow.Name, wide.Name))
                .Bind(_ => Validated($"{narrow.Name}.{wide.Name[1..]}", narrow.Sides.Short, wide.Sides.Long, narrow.Convention));
    }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SheetRoll {
    public static readonly SheetRoll G = new("ANSI G", UnitsNet.Length.FromInches(11), (UnitsNet.Length.FromInches(22.5m), UnitsNet.Length.FromInches(90)));
    public static readonly SheetRoll H = new("ANSI H", UnitsNet.Length.FromInches(28), (UnitsNet.Length.FromInches(44), UnitsNet.Length.FromInches(143)));
    public static readonly SheetRoll J = new("ANSI J", UnitsNet.Length.FromInches(34), (UnitsNet.Length.FromInches(55), UnitsNet.Length.FromInches(176)));
    public static readonly SheetRoll K = new("ANSI K", UnitsNet.Length.FromInches(40), (UnitsNet.Length.FromInches(55), UnitsNet.Length.FromInches(176)));

    public string Name { get; }
    public UnitsNet.Length Width { get; }
    public (UnitsNet.Length Least, UnitsNet.Length Greatest) Lengths { get; }

    public static Clause Source { get; } = Publication.AsmeY14Part1.At("Table 4-2");

    public Fin<SheetSize.Custom> Cut(UnitsNet.Length length)
        => Fault.Unless(length >= Lengths.Least && length <= Lengths.Greatest, DraftingReason.Range, length)
            .Bind(_ => SheetSize.Custom.Validated(Name, Width, length, DraftingConvention.Asme));
}

[SmartEnum]
public sealed partial class SheetOrientation {
    public static readonly SheetOrientation Portrait = new(static size => size.Sides);
    public static readonly SheetOrientation Landscape = new(static size => (size.Sides.Long, size.Sides.Short));

    [UseDelegateFromConstructor]
    public partial (UnitsNet.Length Width, UnitsNet.Length Height) Extent(SheetSize size);
}
