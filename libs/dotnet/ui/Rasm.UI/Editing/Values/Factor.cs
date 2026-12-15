namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal)]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    public static Fin<Factor> Validated(float value) => Fault.Unless(value is > 0f and < float.PositiveInfinity, UIReason.Range, value).Map(_ => new Factor(value));
}
