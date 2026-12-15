namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditPhase {
    public static readonly EditPhase Begin = new(), Preview = new(), Step = new(), Commit = new(), Cancel = new();
}

public sealed record Edit<T>(EditPhase Phase, Func<T, Fin<T>> Change) where T : notnull {
    public static Edit<T> To(EditPhase phase, T value) => new(phase, _ => value);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => new(Phase, outer => read(outer).ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(Change).Bind(next => write(outer, next)));
}

public sealed record Commit<T>(string Name, Func<T, Fin<T>> Change) where T : notnull;
