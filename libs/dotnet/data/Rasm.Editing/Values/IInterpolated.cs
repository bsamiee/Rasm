namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IInterpolated<TSelf> where TSelf : IInterpolated<TSelf> {
    public Option<TSelf> Toward(TSelf to, float progress);

    public float Distance(TSelf to);
}
