using UnitsNet;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class UnitAttribute(object unit) : Attribute {
    public UnitKey Unit { get; } = (Enum)unit;
}

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class UsualAttribute(double low, double high) : Attribute {
    public double Low { get; } = low;
    public double High { get; } = high;
}

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class StepAttribute(double size) : Attribute {
    public double Size { get; } = size;
}
