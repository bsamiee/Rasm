namespace Rasm.RhinoCommon.Documents.Units;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Fidelity {
    public static readonly Fidelity Final = new();
    public static readonly Fidelity Draft = new();
}

public sealed record Conditions(Tolerances Tolerances) {
    public Fidelity Fidelity { get; init; } = Fidelity.Final;

    public Option<IProgress<double>> Progress { get; init; }

    public static implicit operator Conditions(Tolerances tolerances) => new(tolerances);
}
