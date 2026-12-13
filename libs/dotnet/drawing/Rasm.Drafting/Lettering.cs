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
    public static readonly LetteringStandard Iso3098 = new(zoneHeight: UnitsNet.Length.FromMillimeters(3.5m), form: LetteringForm.TypeB, height: static size => size.Sides.Long <= SheetSize.Standard.A2.Sides.Long ? UnitsNet.Length.FromMillimeters(2.5m) : UnitsNet.Length.FromMillimeters(3.5m));
    public static readonly LetteringStandard AsmeY142 = new(zoneHeight: UnitsNet.Length.FromInches(0.24m), form: LetteringForm.TypeB, height: static _ => UnitsNet.Length.FromInches(0.12m));

    public UnitsNet.Length ZoneHeight { get; }
    public LetteringForm Form { get; }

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

public sealed record StyleMetrics(SheetSize Size, DraftingConvention Convention, DrawingScale Scale) {

    // --- [LETTERING]

    public UnitsNet.Length Height => Convention.Lettering.Height(Size);
    public UnitsNet.Length LineThickness => Height / Convention.Lettering.Form.Divisor;
    public UnitsNet.Length LowercaseHeight => LineThickness * Convention.Lettering.Form.Lowercase;
    public UnitsNet.Length CharacterSpacing => LineThickness * 2;
    public UnitsNet.Length BaselineSpacing => LineThickness * Convention.Lettering.Form.Pitch;
    public UnitsNet.Length Resolution => Scale.ToModel(LineThickness);

    // --- [DIMENSIONING]

    public UnitsNet.Length TerminatorLength => Height * Convention.Terminator.Proportion;
    public UnitsNet.Length ExtensionOvershoot => LineThickness * 8;
    public UnitsNet.Length ExtensionGap => LineThickness * 8;
    public UnitsNet.Length DimensionLineSpacing => BaselineSpacing * 2;
    public UnitsNet.Length ReferenceLineLength => LineThickness * 20;
}
