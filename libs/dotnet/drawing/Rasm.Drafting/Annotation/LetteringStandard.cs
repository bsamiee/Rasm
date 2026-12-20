using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextOrientation {
    Aligned,
    Unidirectional,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LetteringForm {
    public static readonly LetteringForm TypeA = new(divisor: 14, lowercase: 10, pitch: 21);
    public static readonly LetteringForm TypeB = new(divisor: 10, lowercase: 7, pitch: 15);

    internal int Divisor { get; }
    internal int Lowercase { get; }
    internal int Pitch { get; }

    public QuantityValue StrokeRatio => QuantityValue.FromTerms(1, Divisor);
    public QuantityValue LowercaseRatio => QuantityValue.FromTerms(Lowercase, Divisor);
    public QuantityValue LineSpacingRatio => QuantityValue.FromTerms(Pitch, Divisor);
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

    public UnitsNet.Length TitleHeight(SheetSize size) => Height(size) * 2;
}
