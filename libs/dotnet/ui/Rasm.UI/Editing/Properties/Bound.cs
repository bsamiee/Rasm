using System.Globalization;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Bound(Key Key, string Name) {
    public Option<string> Help { get; init; }
    public bool Settable { get; init; }
    public bool Mixed { get; init; }
    public Option<Error> Refused { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);

    public abstract bool Changed { get; }

    public abstract string Text { get; }

    public abstract IO<Unit> Reset { get; }

    public abstract IO<Unit> Stepped(int steps, Gear gear);
}

public sealed record Bound<T>(Key Key, string Name, Option<T> Value, Func<Edit<T>, IO<Unit>> Edited) : Bound(Key, Name) where T : notnull {
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<T> Default { get; init; }

    public override bool Changed => Default.Exists(rest => Some(rest) != Value);

    public override string Text => Value.Map(value => Domain.Written(Format, value)).IfNone("");

    public override IO<Unit> Reset => Default.Map(rest => Write(EditPhase.Commit, rest)).IfNone(unitIO);

    public override IO<Unit> Stepped(int steps, Gear gear)
        => Value.Bind(value => Domain.Nudged(value, steps, gear)).Map(moved => IO.lift(moved).Bind(next => Write(EditPhase.Step, next))).IfNone(unitIO);

    public IO<Unit> Write(EditPhase phase, T value) => Edited(Edit<T>.To(phase, value));

    public bool Equals(Bound<T>? other) => other is not null && base.Equals(other) && Value == other.Value && Default == other.Default && Domain == other.Domain;

    public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Value, Default, Domain);
}
