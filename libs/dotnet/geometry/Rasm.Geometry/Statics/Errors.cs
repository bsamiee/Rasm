namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StaticsReason : IFaultReason {
    public static readonly StaticsReason Unstable = new("has no line of thrust in compression");
    public static readonly StaticsReason Unsolved = new("left the solver without an answer");

    public string Message { get; }
}
