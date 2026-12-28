using System.ComponentModel;
using System.Globalization;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SheetSize {
    private SheetSize(string name, UnitsNet.Length width, UnitsNet.Length height, Option<Clause> source = default)
        => (Name, Sides, Source) = (name, width <= height ? (width, height) : (height, width), source);

    public string Name { get; }
    public (UnitsNet.Length Short, UnitsNet.Length Long) Sides { get; private init; }
    public Option<Clause> Source { get; }
    [Description("Width of the roll this size is cut from, and the lengths it can be cut to")]
    public Option<(UnitsNet.Length Width, UnitsNet.Length Least, UnitsNet.Length Greatest)> Roll { get; private init; }

    public bool IsMetric => Sides.Short.Unit is not (LengthUnit.Inch or LengthUnit.Foot);
    public QuantityValue AspectRatio => Sides.Long / Sides.Short;
    public UnitsNet.Area Area => Sides.Short * Sides.Long;

    // --- [ISO_A]

    public static readonly SheetSize A0 = Millimeters("A0", 841, 1189);
    public static readonly SheetSize A1 = Millimeters("A1", 594, 841);
    public static readonly SheetSize A2 = Millimeters("A2", 420, 594);
    public static readonly SheetSize A3 = Millimeters("A3", 297, 420);
    public static readonly SheetSize A4 = Millimeters("A4", 210, 297);

    public static Seq<SheetSize> Iso { get; } = [A0, A1, A2, A3, A4];

    // --- [ANSI]

    public static readonly SheetSize AnsiA = Inches("ANSI A", 8.5m, 11, AnsiSource("Table 4-1"));
    public static readonly SheetSize AnsiB = Inches("ANSI B", 11, 17, AnsiSource("Table 4-1"));
    public static readonly SheetSize AnsiC = Inches("ANSI C", 17, 22, AnsiSource("Table 4-1"));
    public static readonly SheetSize AnsiD = Inches("ANSI D", 22, 34, AnsiSource("Table 4-1"));
    public static readonly SheetSize AnsiE = Inches("ANSI E", 34, 44, AnsiSource("Table 4-1"));
    public static readonly SheetSize AnsiF = Inches("ANSI F", 28, 40, AnsiSource("Table 4-1"));

    public static Seq<SheetSize> Ansi { get; } = [AnsiA, AnsiB, AnsiC, AnsiD, AnsiE, AnsiF];

    // --- [ANSI_ROLLS]

    public static readonly SheetSize AnsiG = Rolled("ANSI G", 11, 22.5m, 90);
    public static readonly SheetSize AnsiH = Rolled("ANSI H", 28, 44, 143);
    public static readonly SheetSize AnsiJ = Rolled("ANSI J", 34, 55, 176);
    public static readonly SheetSize AnsiK = Rolled("ANSI K", 40, 55, 176);

    // --- [ARCHITECTURAL]

    public static readonly SheetSize ArchA = Inches("ARCH A", 9, 12, ArchSource);
    public static readonly SheetSize ArchB = Inches("ARCH B", 12, 18, ArchSource);
    public static readonly SheetSize ArchC = Inches("ARCH C", 18, 24, ArchSource);
    public static readonly SheetSize ArchD = Inches("ARCH D", 24, 36, ArchSource);
    public static readonly SheetSize ArchE1 = Inches("ARCH E1", 30, 42, ArchSource);
    public static readonly SheetSize ArchE = Inches("ARCH E", 36, 48, ArchSource);

    public static Seq<SheetSize> Architectural { get; } = [ArchA, ArchB, ArchC, ArchD, ArchE1, ArchE];

    public static Seq<SheetSize> Published => Iso + Ansi + Architectural;

    private static Clause ArchSource => Publication.Ncs.At("UDS 2.2");

    private static Clause AnsiSource(string table) => Publication.AsmeY14Part1.At(table);

    private static SheetSize Millimeters(string name, int width, int height)
        => new(name, UnitsNet.Length.FromMillimeters(width), UnitsNet.Length.FromMillimeters(height), Publication.Iso5457.At("Table 1"));

    private static SheetSize Inches(string name, decimal width, decimal height, Clause source)
        => new(name, UnitsNet.Length.FromInches(width), UnitsNet.Length.FromInches(height), source);

    private static SheetSize Rolled(string name, decimal width, decimal least, decimal greatest) => Inches(name, width, least, AnsiSource("Table 4-2")) with {
        Roll = (UnitsNet.Length.FromInches(width), UnitsNet.Length.FromInches(least), UnitsNet.Length.FromInches(greatest)),
    };

    // --- [OFFICE]

    [MethodShape]
    [Description("A size of your own, refused where the binding and border of its practice, ISO without one, leave no room to draw")]
    public static Fin<SheetSize> Validated(string name, UnitsNet.Length width, UnitsNet.Length height, Option<DraftingConvention> convention = default) {
        SheetSize candidate = new(name.Trim(), width, height);
        DraftingConvention practice = convention.IfNone(static () => DraftingConvention.Iso);
        UnitsNet.Length border = practice.Frame.Border.At(candidate);
        UnitsNet.Length needed = UnitMath.Max(practice.Frame.Binding + border, border * 2);
        return (Fault.Unless(candidate.Name.Length > 0, DraftingReason.Blank, nameof(Name)),
                Fault.Unless(!Published.Exists(size => string.Equals(size.Name, candidate.Name, StringComparison.OrdinalIgnoreCase)), DraftingReason.Repeated, name),
                Fault.Unless(SheetBounds.Positive(width) && SheetBounds.Positive(height) && candidate.Sides.Short > needed, DraftingReason.Range, string.Create(
                    CultureInfo.InvariantCulture, $"{width} by {height}, where {practice.Name} needs a short side over {needed} for its binding and border,")))
            .Apply((_, _, _) => candidate).As();
    }

    public static Fin<SheetSize> OnRoll(
        string name, UnitsNet.Length width, UnitsNet.Length least, UnitsNet.Length greatest, Option<DraftingConvention> convention = default)
        => Fault.Unless(least <= greatest, DraftingReason.Order, (least, greatest))
            .Bind(_ => Validated(name, width, least, convention)).Map(size => size with { Roll = (width, least, greatest) });

    public Fin<SheetSize> Cut(UnitsNet.Length length)
        => Roll.ToFin(Fault.Of(DraftingReason.Missing, nameof(Roll))).Bind(roll => Fault.Unless(length >= roll.Least && length <= roll.Greatest, DraftingReason.Range, length)
            .Map(_ => this with { Sides = length <= roll.Width ? (length, roll.Width) : (roll.Width, length) }));

    [Description("The short side of this ISO size with the long side of a larger one, as A3.1")]
    public Fin<SheetSize> Elongated(SheetSize wide)
        => Fault.Unless(Iso.Exists(Equals) && Iso.Exists(wide.Equals) && wide.Sides.Long > Sides.Long, DraftingReason.Order, (Name, wide.Name))
            .Map(_ => new SheetSize($"{Name}.{wide.Name[1..]}", Sides.Short, wide.Sides.Long, Source));

    public override string ToString() => Name;
}

[SmartEnum]
public sealed partial class SheetOrientation {
    public static readonly SheetOrientation Portrait = new(static size => size.Sides);
    public static readonly SheetOrientation Landscape = new(static size => (size.Sides.Long, size.Sides.Short));

    [UseDelegateFromConstructor]
    public partial (UnitsNet.Length Width, UnitsNet.Length Height) Extent(SheetSize size);
}
