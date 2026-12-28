using System.ComponentModel;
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

    [Description("Typed as text in a field, so it rests while a field has the keyboard")]
    internal bool Rests
        => (Modifiers & ~KeyModifiers.Shift) is KeyModifiers.None && Key.Canonical is not (ConsoleKey and >= ConsoleKey.F1 and <= ConsoleKey.F24);

    // --- [MATCHING]

    public virtual bool Equals([NotNullWhen(true)] Shortcut? other)
        => other is not null && EqualityContract == other.EqualityContract && Modifiers == other.Modifiers && Key.Canonical == other.Key.Canonical;

    public override int GetHashCode() => HashCode.Combine(EqualityContract, Modifiers, Key.Canonical);

    public Seq<(KeyEquivalent Key, KeyModifiers Modifiers)> Sequence
        => this switch {
            Pressed pressed => pressed.Strokes.Map(static chord => (Key: chord.Key.Canonical, chord.Modifiers)),
            Held => [(Key.Canonical, Modifiers)],
        };

    public bool Struck(KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null)
        => Matches((Key, Modifiers), (key, modifiers), convention ?? ModifierConvention.Current);

    public bool ConflictsWith(Shortcut other, ModifierConvention? convention = null)
        => Sequence.Zip(other.Sequence).ForAll(pair => Matches(pair.First, pair.Second, convention ?? ModifierConvention.Current));

    private static bool Matches((KeyEquivalent Key, KeyModifiers Modifiers) first, (KeyEquivalent Key, KeyModifiers Modifiers) second, ModifierConvention convention)
        => convention.Normalize(first.Modifiers) == convention.Normalize(second.Modifiers) && first.Key.Canonical == second.Key.Canonical;

    // --- [CHORDS]

    [Description("What one stroke fires and what it arms for the next. Shortcuts that wait for this stroke come before the others")]
    public static (Seq<TTarget> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advance<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> bindings, Seq<(TTarget Target, Pressed Pending)> armed, KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null) {
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Pressed Next)> next) = Advanced(bindings, armed, keys => keys.Struck(key, modifiers, convention));
        return (fired.Map(static row => row.Target), next);
    }

    internal static (Seq<(TTarget Target, Shortcut Keys)> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advanced<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> bindings, Seq<(TTarget Target, Pressed Pending)> armed, Func<Shortcut, bool> struck) {
        Seq<(TTarget Target, Shortcut Keys)> continued = armed.Map(static row => (row.Target, Keys: (Shortcut)row.Pending)).Filter(row => struck(row.Keys)).Strict();
        return (continued.IsEmpty ? bindings.Filter(row => struck(row.Keys)).Strict() : continued).Partition(static row => row.Keys is Pressed { Then.IsSome: true }) switch {
            (var pending, var fired) => (fired, pending.Choose(static row => row.Keys is Pressed { Then: var then } ? then.Map(rest => (row.Target, rest)) : None).Strict()),
        };
    }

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

internal sealed record PendingChord<TTarget>(Seq<(TTarget Target, Shortcut.Pressed Next)> Armed, NodaTime.Duration Due) {
    internal Option<PendingChord<TTarget>> Filtered(Func<TTarget, bool> keep)
        => Some(this with { Armed = Armed.Filter(row => keep(row.Target)).Strict() }).Filter(static kept => !kept.Armed.IsEmpty);

    internal static (Option<(TTarget Target, Shortcut Keys)> Fired, Option<PendingChord<TTarget>> Pending) Struck(
        Option<PendingChord<TTarget>> pending, Seq<(TTarget Target, Shortcut Keys)> bindings, Func<Shortcut, bool> struck, NodaTime.Duration now, NodaTime.Duration wait) {
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Shortcut.Pressed Next)> armed) =
            Shortcut.Advanced(bindings, pending.Filter(held => now < held.Due).Map(static held => held.Armed).IfNone([]), struck);
        return (fired.Head, Some(new PendingChord<TTarget>(armed, now + wait)).Filter(next => fired.IsEmpty && !next.Armed.IsEmpty));
    }
}
