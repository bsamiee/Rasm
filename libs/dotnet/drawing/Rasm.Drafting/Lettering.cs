using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(divisor: 14, lowercase: 10, pitch: 21);
    public static readonly LetteringForm TypeB = new(divisor: 10, lowercase: 7, pitch: 15);

    internal int Divisor { get; }
    internal int Lowercase { get; }
    internal int Pitch { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringStandard {
    public static readonly LetteringStandard Iso3098 = new(
        UnitsNet.Length.FromMillimeters(3.5m),
        static size => UnitsNet.Length.FromMillimeters(size.Sides.Long <= SheetSize.Standard.A2.Sides.Long ? 2.5m : 3.5m));
    public static readonly LetteringStandard AsmeY142 = new(zoneHeight: UnitsNet.Length.FromInches(0.24m), height: static _ => UnitsNet.Length.FromInches(0.12m));

    public UnitsNet.Length ZoneHeight { get; }

    [UseDelegateFromConstructor]
    public partial UnitsNet.Length Height(SheetSize size);
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {
    public static readonly Terminator ClosedArrow = new(proportion: 1);
    public static readonly Terminator OpenArrow = new(proportion: 1);
    public static readonly Terminator Oblique = new(proportion: 1);
    public static readonly Terminator Dot = new(proportion: QuantityValue.FromTerms(1, 2));

    internal QuantityValue Proportion { get; }
}

public sealed record StyleMetrics {

    // --- [LETTERING]

    public StyleMetrics(SheetSize size, DraftingConvention convention, DrawingScale scale, Option<LetteringForm> form = default) {
        (Size, Convention, Scale, Form) = (size, convention, scale, form.IfNone(LetteringForm.TypeB));
        Height = convention.Lettering.Height(size);
        LineThickness = Height / Form.Divisor;
        BaselineSpacing = LineThickness * Form.Pitch;
    }

    public SheetSize Size { get; }
    public DraftingConvention Convention { get; }
    public DrawingScale Scale { get; }
    public LetteringForm Form { get; }
    public UnitsNet.Length Height { get; }
    public UnitsNet.Length LineThickness { get; }
    public UnitsNet.Length BaselineSpacing { get; }
    public UnitsNet.Length LowercaseHeight => LineThickness * Form.Lowercase;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);

    // --- [DIMENSIONING]

    public UnitsNet.Length TerminatorLength => Height * Convention.Terminator.Proportion;
    public UnitsNet.Length ExtensionOffset => LineThickness * 8;
    public UnitsNet.Length DimensionLineSpacing => BaselineSpacing * 2;
    public UnitsNet.Length ReferenceLineLength => LineThickness * 20;
}
