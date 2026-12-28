using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.Editing;
using SuperLinq;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Shortcut(KeyEquivalent Key) {
    public sealed record Pressed(KeyEquivalent Key) : Shortcut(Key), Semigroup<Pressed> {
        public Option<Pressed> Then { get; init; }

        internal Seq<Pressed> Strokes => toSeq(SuperEnumerable.Generate(Some(this), static next => next.Bind(static chord => chord.Then))
            .TakeWhile(static next => next.IsSome)).Somes();

        public Pressed Combine(Pressed rhs) => Strokes.Rev().Fold(rhs, static (tail, stroke) => stroke with { Then = tail });

        public static Pressed operator +(Pressed lhs, Pressed rhs) => lhs.Combine(rhs);
    }

    public sealed record Held(KeyEquivalent Key) : Shortcut(Key);

    private static readonly FrozenDictionary<KeyEquivalent, ConsoleKey> s_named = Enum.GetValues<ConsoleKey>()
        .GroupBy(static key => ((KeyEquivalent)key).Canonical).ToFrozenDictionary(static group => group.Key, static group => group.First());

    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Primary;

    internal bool Rests
        => (Modifiers.Canonical & (KeyModifiers.Primary | KeyModifiers.Control | KeyModifiers.Option)) is KeyModifiers.None
            && Key.Canonical is not (ConsoleKey and >= ConsoleKey.F1 and <= ConsoleKey.F24);

    // --- [MATCHING]

    public virtual bool Equals([NotNullWhen(true)] Shortcut? other)
        => other is not null && EqualityContract == other.EqualityContract && Modifiers.Canonical == other.Modifiers.Canonical && Key.Canonical == other.Key.Canonical;

    public override int GetHashCode() => HashCode.Combine(EqualityContract, Modifiers.Canonical, Key.Canonical);

    public Seq<(KeyEquivalent Key, KeyModifiers Modifiers)> Sequence
        => this switch {
            Pressed pressed => pressed.Strokes.Map(static chord => (Key: chord.Key.Canonical, Modifiers: chord.Modifiers.Canonical)),
            Held => [(Key.Canonical, Modifiers.Canonical)],
        };

    public bool Struck(KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null)
        => Matches((Key, Modifiers), (key, modifiers), convention ?? ModifierConvention.Current);

    public bool ConflictsWith(Shortcut other, ModifierConvention? convention = null)
        => Sequence.Zip(other.Sequence).ForAll(pair => Matches(pair.First, pair.Second, convention ?? ModifierConvention.Current));

    private static bool Matches((KeyEquivalent Key, KeyModifiers Modifiers) first, (KeyEquivalent Key, KeyModifiers Modifiers) second, ModifierConvention convention)
        => convention.Normalize(first.Modifiers) == convention.Normalize(second.Modifiers) && first.Key.Canonical == second.Key.Canonical;

    // --- [CHORDS]

    public static (Seq<TTarget> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advance<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> bindings, Seq<(TTarget Target, Pressed Pending)> armed, KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null) {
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

    // --- [SPELLING]

    internal string Spelled => Spell();

    public string Spell(ModifierConvention? convention = null, CultureInfo? culture = null, Messages? messages = null) {
        ModifierConvention host = convention ?? ModifierConvention.Current;
        Messages catalog = (messages ?? Messages.Empty) | Messages.Of(typeof(Shortcut).Assembly);
        return string.Join(' ', Sequence.Map(stroke => host.Format(stroke.Modifiers) + Label(stroke.Key)));

        string Label(KeyEquivalent key)
            => host.KeySign(key).IfNone(() => {
                string plain = key switch {
                    char glyph => char.ToString(char.ToUpperInvariant(glyph)),
                    ConsoleKey unsigned => unsigned.ToString(),
                    null => "",
                };
                return s_named.TryGetValue(key, out ConsoleKey named)
                    ? catalog.Localized(culture ?? CultureInfo.CurrentUICulture, $"{nameof(ConsoleKey)}.{named}", plain) : plain;
            });
    }
}
