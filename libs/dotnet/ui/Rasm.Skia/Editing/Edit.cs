using System.Globalization;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Skia.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditPhase {
    public static readonly EditPhase Begin = new();
    public static readonly EditPhase Preview = new();
    public static readonly EditPhase Step = new();
    public static readonly EditPhase Commit = new();
    public static readonly EditPhase Cancel = new();
}

public sealed record Edit<T>(EditPhase Phase, Func<T, Fin<T>> Change) where T : notnull {
    public Option<T> Value { get; init; }
    internal Option<Func<T, Fin<T>>> Border { get; init; }
    internal Option<HashSet<Key>> Selection { get; init; }
    internal HashSet<Key> Fields { get; init; }

    public Fin<T> From(Option<T> current) => (current || Value).ToFin(Fault.Of(SkiaReason.Missing, typeof(T))).Bind(Change);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => new(Phase, outer => From(read(outer)).Bind(next => write(outer, next))) {
            Selection = Selection,
            Fields = Fields,
            Border = Border.Map<Func<TOuter, Fin<TOuter>>>(border =>
                outer => (this with { Change = border }).From(read(outer)).Bind(next => write(outer, next))),
        };
}

public sealed record Snapshot<T>(Seq<T> Targets, Func<Property<T>, Edit<T>, IO<Unit>> Edited) where T : notnull {
    internal Option<Seq<T>> Committed { get; init; }
    public Option<T> Default { get; init; }
    public HashMap<Key, Error> Refused { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Held { get; init; }
    public HashSet<Key> Locked { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Edit {
    public static Edit<T> To<T>(EditPhase phase, T value) where T : notnull => new(phase, _ => value) { Value = value };
}
