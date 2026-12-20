using System.Diagnostics.CodeAnalysis;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [MODELS] --------------------------------------------------------------------------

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
