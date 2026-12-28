using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(divisor: 14, lowercase: 10, pitch: 21);
    public static readonly LetteringForm TypeB = new(divisor: 10, lowercase: 7, pitch: 15);

    internal int Divisor { get; }
    internal int Lowercase { get; }
    internal int Pitch { get; }

    public static Clause Source { get; } = Publication.Iso3098.At("Tables 1 and 2");

    public QuantityValue StrokeRatio => QuantityValue.FromTerms(1, Divisor);
    public QuantityValue LowercaseRatio => QuantityValue.FromTerms(Lowercase, Divisor);
    public QuantityValue LineSpacingRatio => QuantityValue.FromTerms(Pitch, Divisor);
}

public sealed record Lettering {
    private Lettering(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form) => (Height, TitleHeight, Form) = (height, titleHeight, form);

    public SizeTable<UnitsNet.Length> Height { get; }
    public SizeTable<UnitsNet.Length> TitleHeight { get; }
    public LetteringForm Form { get; }
    public Option<Clause> Source { get; private init; }

    public static Seq<UnitsNet.Length> Series { get; } = Seq(1.8m, 2.5m, 3.5m, 5m, 7m, 10m, 14m, 20m).Map(static height => UnitsNet.Length.FromMillimeters(height)).Strict();

    // --- [PUBLISHED]

    public static readonly Lettering As1100 = new(
        new(UnitsNet.Length.FromMillimeters(2.5m), (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(3.5m))),
        new(UnitsNet.Length.FromMillimeters(5), (UnitsNet.Length.FromMillimeters(594), UnitsNet.Length.FromMillimeters(7))),
        LetteringForm.TypeB) { Source = Publication.As1100Part101.At("Table 4.1") };
    public static readonly Lettering AsmeY14 = new(
        UnitsNet.Length.FromInches(0.12m),
        new(UnitsNet.Length.FromInches(0.12m), (UnitsNet.Length.FromInches(17), UnitsNet.Length.FromInches(0.24m))),
        LetteringForm.TypeB) { Source = Publication.AsmeY14Part2.At("Table I-1") };
    public static readonly Lettering Ncs = new(
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 32)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(7, 32)),
        LetteringForm.TypeB) { Source = Publication.Ncs.At("UDS 4.2, Graphic Conventions for Text and Notes") };

    [MethodShape]
    public static Fin<Lettering> Validated(SizeTable<UnitsNet.Length> height, SizeTable<UnitsNet.Length> titleHeight, LetteringForm form)
        => Seq(height, titleHeight).Bind(static table => table.Value.Cons(table.Larger.Map(static row => row.Value)))
            .Map(static (size, index) => Fault.Unless(SheetBounds.Positive(size), DraftingReason.Range, size, index)).Traverse(static held => held).As()
            .Map(_ => new Lettering(height, titleHeight, form));
}
