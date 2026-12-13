namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDefined<TDefinition> {
    public static abstract TDefinition Definition { get; }
}
