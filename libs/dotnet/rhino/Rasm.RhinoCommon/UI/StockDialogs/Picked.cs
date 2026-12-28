namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Picked<T>(T Value, string Name) where T : notnull {
    public override string ToString() => Name;
}
