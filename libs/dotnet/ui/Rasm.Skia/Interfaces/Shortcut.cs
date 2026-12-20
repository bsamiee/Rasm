using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.Skia.Input;
using SuperLinq;

namespace Rasm.Skia.Interfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum KeyModifiers { None = 0, Primary = 1, Option = 1 << 1, Shift = 1 << 2, Control = 1 << 3 }

// --- [MODELS] --------------------------------------------------------------------------

public readonly union KeyName(char, ConsoleKey) : IEquatable<KeyName> {
    public static bool operator ==(KeyName left, KeyName right) => left.Equals(right);

    public static bool operator !=(KeyName left, KeyName right) => !left.Equals(right);

    public bool Equals(KeyName other) => Equals(Value, other.Value);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is KeyName other && Equals(other);

    public override int GetHashCode() => HashCode.Combine(Value);
}

public closed record Shortcut(KeyName Key) {
    private static readonly FrozenDictionary<KeyName, ConsoleKey> s_named = Enum.GetValues<ConsoleKey>()
        .GroupBy(static key => ((KeyName)key).Canonical).ToFrozenDictionary(static group => group.Key, static group => group.First());

    // --- [STATE]

    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Primary;

    internal bool Rests
        => (Modifiers.Canonical & (KeyModifiers.Primary | KeyModifiers.Control | KeyModifiers.Option)) is KeyModifiers.None
            && Key.Canonical is not (ConsoleKey and >= ConsoleKey.F1 and <= ConsoleKey.F24);

    // --- [IDENTITY]

    public virtual bool Equals([NotNullWhen(true)] Shortcut? other)
        => other is not null && EqualityContract == other.EqualityContract && Modifiers.Canonical == other.Modifiers.Canonical && Key.Canonical == other.Key.Canonical;

    public override int GetHashCode() => HashCode.Combine(EqualityContract, Modifiers.Canonical, Key.Canonical);

    public Seq<(KeyName Key, KeyModifiers Modifiers)> Sequence
        => this switch {
            Pressed pressed => pressed.Strokes.Map(static chord => (Key: chord.Key.Canonical, Modifiers: chord.Modifiers.Canonical)),
            Held => [(Key.Canonical, Modifiers.Canonical)],
        };

    public bool Struck(KeyName key, KeyModifiers modifiers, ModifierConvention? convention = null)
        => Matches((Key, Modifiers), (key, modifiers), convention ?? ModifierConvention.Current);

    public bool ConflictsWith(Shortcut other, ModifierConvention? convention = null)
        => Sequence.Zip(other.Sequence).ForAll(pair => Matches(pair.First, pair.Second, convention ?? ModifierConvention.Current));

    private static bool Matches((KeyName Key, KeyModifiers Modifiers) first, (KeyName Key, KeyModifiers Modifiers) second, ModifierConvention convention)
        => convention.Normalize(first.Modifiers) == convention.Normalize(second.Modifiers) && first.Key.Canonical == second.Key.Canonical;

    // --- [COMPOSITION]

    public static (Seq<TTarget> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advance<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> bindings, Seq<(TTarget Target, Pressed Pending)> armed, KeyName key, KeyModifiers modifiers, ModifierConvention? convention = null) {
        bool Strikes((TTarget Target, Shortcut Keys) row) => row.Keys.Struck(key, modifiers, convention);
        Seq<(TTarget Target, Shortcut Keys)> continued = armed.Map(static row => (row.Target, Keys: (Shortcut)row.Pending)).Filter(Strikes).Strict();
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Pressed Next)> next) = Advance(continued.IsEmpty ? bindings.Filter(Strikes) : continued);
        return (fired.Map(static entry => entry.Target), next);
    }

    public static (Seq<(TTarget Target, Shortcut Keys)> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advance<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> struck)
        => struck.Strict().Partition(static row => row.Keys is Pressed { Then.IsSome: true }) switch {
            (var pending, var fired) => (fired, pending.Choose(static row => row.Keys is Pressed { Then: var then } ? then.Map(rest => (row.Target, rest)) : None)),
        };

    // --- [SIGNS]

    internal string Spelled => Spell();

    public string Spell(ModifierConvention? convention = null, CultureInfo? culture = null, Messages? messages = null) {
        ModifierConvention host = convention ?? ModifierConvention.Current;
        Messages catalog = messages ?? Messages.Of(typeof(Shortcut).Assembly);
        bool localize = host.KeySign == ModifierConvention.Standard.KeySign || host.KeySign == ModifierConvention.Apple.KeySign;
        return string.Join(' ', Sequence.Map(stroke => host.Format(stroke.Modifiers) + Label(stroke.Key)));

        string Label(KeyName key) {
            string sign = host.KeySign(key);
            return localize && sign.Any(char.IsLetter) && s_named.TryGetValue(key, out ConsoleKey named)
                ? catalog.Localized(culture ?? CultureInfo.CurrentUICulture, $"{nameof(ConsoleKey)}.{named}", sign) : sign;
        }
    }

    // --- [CASES]

    public sealed record Pressed(KeyName Key) : Shortcut(Key), Semigroup<Pressed> {
        public Option<Pressed> Then { get; init; }

        internal Seq<Pressed> Strokes => toSeq(SuperEnumerable.Generate(Some(this), static next => next.Bind(static chord => chord.Then))
            .TakeWhile(static next => next.IsSome)).Somes();

        public Pressed Combine(Pressed rhs) => Strokes.Rev().Fold(rhs, static (tail, stroke) => stroke with { Then = tail });

        public static Pressed operator +(Pressed lhs, Pressed rhs) => lhs.Combine(rhs);
    }

    public sealed record Held(KeyName Key) : Shortcut(Key);
}
