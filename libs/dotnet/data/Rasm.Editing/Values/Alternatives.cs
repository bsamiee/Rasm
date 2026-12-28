using System.ComponentModel;
using Rasm.Editing.Properties;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One case of several, which keeps what every other case was set to for when it is chosen again")]
public sealed record Alternatives<T>(T Value) where T : notnull {
    public HashMap<Key, T> Kept { get; init; }

    [Description("Takes another value. A case given in its first state returns with the settings it had")]
    public Alternatives<T> With(T value)
        => StateShape.Of<T>() is StateShape.Cases cases && KindOf(cases, Value).ToSeq() is [var held] && KindOf(cases, value).ToSeq() is [var next] && held != next
            ? new(Kept.Find(next).Filter(_ => cases.Instances.Exists(seed => seed.Equals(value))).IfNone(value)) {
                Kept = Kept.Remove(next).AddOrUpdate(held, Value),
            }
            : this with { Value = value };

    private static Option<Key.Named> KindOf(StateShape.Cases cases, T value)
        => cases.Unmarshal(value).Bind(row => cases.Variants.At(row.Index)).Map(static variant => new Key.Named(variant.Identifier));
}
