using System.Globalization;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditPhase {
    public static readonly EditPhase Begin = new();
    public static readonly EditPhase Preview = new();
    public static readonly EditPhase Step = new();
    public static readonly EditPhase Commit = new();
    public static readonly EditPhase Cancel = new();
}

public sealed record Edit<T>(EditPhase Phase, Func<T, Fin<T>> Change) where T : notnull {
    public Func<T, Fin<T>> Change {
        get;
        init => (field, Replaces) = (value, false);
    } = Change;

    public Option<T> Value { get; init; }
    internal bool Replaces { get; init; }
    internal Option<Func<T, Fin<T>>> Border { get; init; }
    internal Option<HashSet<Key>> Selection { get; init; }
    public HashSet<Key> Fields { get; init; }

    public Fin<T> From(Option<T> current) => Input(current).Bind(Change);

    private Fin<T> Input(Option<T> current) => (current || Value).ToFin(Fault.Of(EditingReason.Missing, typeof(T)));

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => Lifted<TOuter>((outer, change) => Input(read(outer)).Bind(change).Bind(next => write(outer, next)));

    public Edit<TOuter> Lifted<TOuter>(Func<TOuter, Func<T, Fin<T>>, Fin<TOuter>> rewrite) where TOuter : notnull
        => new(Phase, outer => rewrite(outer, Change)) {
            Selection = Selection,
            Fields = Fields,
            Border = Border.Map<Func<TOuter, Fin<TOuter>>>(border => outer => rewrite(outer, border)),
        };
}

public abstract class StagedEdit {
    public Key Field { get; }
    public EditPhase Phase { get; }

    private protected StagedEdit(Key field, EditPhase phase) => (Field, Phase) = (field, phase);
}

public sealed record Snapshot<T>(Seq<T> Targets, Func<Property<T>, Edit<T>, IO<Unit>> Edited) where T : notnull {
    public Seq<T> Targets {
        get;
        init => (field, Staging) = (value, field == value ? Staging : None);
    } = Targets;

    public Func<Property<T>, Edit<T>, IO<Unit>> Edited {
        get;
        init => (field, Staging) = (value, None);
    } = Edited;

    internal Option<Func<Property<T>, Edit<T>, StagedEdit>> Staging { get; init; }
    internal Option<Seq<T>> Undrafted { get; init; }
    public Seq<T> Committed => Undrafted.IfNone(Targets);
    public Option<HashSet<Key>> Selection {
        get;
        init => (field, Staging) = (value, field == value ? Staging : None);
    }
    public Option<T> Default { get; init; }
    public HashMap<Key, Error> Refused { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Held { get; init; }
    public HashSet<Key> Locked { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);

    public Option<StagedEdit> Stage(Property<T> property, Edit<T> edit) => Staging.Map(stage => stage(property, edit));

    public Snapshot<TInner> In<TInner>(Func<T, Option<TInner>> read, Func<T, TInner, Fin<T>> write) where TInner : notnull {
        Func<Property<TInner>, Edit<TInner>, TResult> Lift<TResult>(Func<Property<T>, Edit<T>, TResult> use)
            => (property, edit) => use(property.Under(read, write), edit.In(read, write));

        return new(Targets.Choose(read), Lift(Edited)) {
            Default = Default.Bind(read),
            Undrafted = Undrafted.Map(targets => targets.Choose(read)),
            Selection = Selection,
            Staging = Staging.Map(Lift),
            Refused = Refused,
            Hovered = Hovered,
            Held = Held,
            Locked = Locked,
            Format = Format,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Edit {
    public static Edit<T> To<T>(EditPhase phase, T value) where T : notnull => new(phase, _ => value) { Value = value, Replaces = true };
}
