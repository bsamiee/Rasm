using System.ComponentModel;
using Rasm.Editing.Properties;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One case of several, which keeps what every other case was set to for when it is chosen again")]
public sealed record Alternatives<T>(T Value) where T : notnull {
    public HashMap<Key, T> Kept { get; init; }

    [Description("Takes another value. A case given in its first state returns with the settings it had")]
    public Alternatives<T> With(T value) {
        (Key held, Key next) = (KindOf(Value), KindOf(value));
        return held == next ? this with { Value = value }
            : new(Kept.Find(next).Filter(_ => StateShape.Of<T>() is StateShape.Cases { Instances: var seeds } && seeds.Exists(seed => seed.Equals(value))).IfNone(value)) {
                Kept = Kept.Remove(next).AddOrUpdate(held, Value),
            };
    }

    private static Key KindOf(T value)
        => new Key.Named((StateShape.Of<T>() is StateShape.Cases cases ? cases.Unmarshal(value).Bind(row => cases.Variants.At(row.Index)) : None)
            .Map(static variant => variant.Identifier).IfNone(""));
}
