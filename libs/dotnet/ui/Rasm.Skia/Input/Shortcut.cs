using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Shortcut(KeyEquivalent Key) {
    public sealed record Pressed(KeyEquivalent Key) : Shortcut(Key), Semigroup<Pressed> {
        public Option<Pressed> Then { get; init; }

        internal Seq<Pressed> Strokes => toSeq(LanguageExt.List.unfold(this, static chord => chord.Then));

        public Pressed Combine(Pressed rhs) => Strokes.Rev().Fold(rhs, static (tail, stroke) => stroke with { Then = tail });

        public static Pressed operator +(Pressed lhs, Pressed rhs) => lhs.Combine(rhs);
    }

    public sealed record Held(KeyEquivalent Key) : Shortcut(Key);

    private static readonly FrozenDictionary<KeyEquivalent, ConsoleKey> s_named = Enum.GetValues<ConsoleKey>()
        .GroupBy(static key => ((KeyEquivalent)key).Canonical).ToFrozenDictionary(static group => group.Key, static group => group.First());

    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Primary;

    public Seq<(KeyEquivalent Key, KeyModifiers Modifiers)> Sequence
        => this switch {
            Pressed pressed => pressed.Strokes.Map(static chord => (Key: chord.Key.Canonical, chord.Modifiers)),
            Held => [(Key.Canonical, Modifiers)],
        };

    public virtual bool Equals([NotNullWhen(true)] Shortcut? other)
        => other is not null && EqualityContract == other.EqualityContract && Modifiers == other.Modifiers && Key.Canonical == other.Key.Canonical;

    public override int GetHashCode() => HashCode.Combine(EqualityContract, Modifiers, Key.Canonical);

    public bool Struck(KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null)
        => Matches((Key, Modifiers), (key, modifiers), convention ?? ModifierConvention.Current);

    public bool ConflictsWith(Shortcut other, ModifierConvention? convention = null)
        => Sequence.Zip(other.Sequence).ForAll(pair => Matches(pair.First, pair.Second, convention ?? ModifierConvention.Current));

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

    public static (Seq<TTarget> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advance<TTarget>(
        Seq<(TTarget Target, Shortcut Keys)> bindings, Seq<(TTarget Target, Pressed Pending)> armed, KeyEquivalent key, KeyModifiers modifiers, ModifierConvention? convention = null) {
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Pressed Next)> next) =
            Advanced(match => bindings.Filter(row => match(row.Keys)), armed, keys => keys.Struck(key, modifiers, convention));
        return (fired.Map(static row => row.Target), next);
    }

    internal static (Seq<(TTarget Target, Shortcut Keys)> Fired, Seq<(TTarget Target, Pressed Next)> Armed) Advanced<TTarget>(
        Func<Func<Shortcut, bool>, Seq<(TTarget Target, Shortcut Keys)>> bindings, Seq<(TTarget Target, Pressed Pending)> armed, Func<Shortcut, bool> struck) {
        Seq<(TTarget Target, Shortcut Keys)> continued = armed.Filter(row => struck(row.Pending)).Map(static row => (row.Target, Keys: (Shortcut)row.Pending));
        return (continued.IsEmpty ? bindings(struck) : continued).Partition(static row => row.Keys is Pressed { Then.IsSome: true }) switch {
            (var pending, var fired) => (fired, pending.Choose(static row => row.Keys is Pressed { Then: var then } ? then.Map(rest => (row.Target, rest)) : None).Strict()),
        };
    }

    internal static bool Matches((KeyEquivalent Key, KeyModifiers Modifiers) first, (KeyEquivalent Key, KeyModifiers Modifiers) second, ModifierConvention convention)
        => convention.Normalize(first.Modifiers) == convention.Normalize(second.Modifiers) && first.Key.Canonical == second.Key.Canonical;
}

internal sealed record PendingChord<TTarget>(Seq<(TTarget Target, Shortcut.Pressed Next)> Armed, NodaTime.Duration Due) {
    internal Option<PendingChord<TTarget>> Filtered(Func<TTarget, bool> keep)
        => Some(this with { Armed = Armed.Filter(row => keep(row.Target)).Strict() }).Filter(static kept => !kept.Armed.IsEmpty);

    internal static Option<(Option<TTarget> Fired, Option<PendingChord<TTarget>> Pending, HashMap<KeyEquivalent, TRelease> Holding)> Struck<TRelease>(
        Option<PendingChord<TTarget>> pending, HashMap<KeyEquivalent, TRelease> holding,
        Func<Func<Shortcut, bool>, Seq<(TTarget Target, Shortcut Keys)>> bindings, InputEvent.Pressed pressed, HostAppearance host, NodaTime.Duration now,
        bool typing, Func<TTarget, Option<TRelease>> release) {
        KeyEquivalent key = pressed.Key.Canonical;
        bool reserved = typing && ((pressed.Modifiers is KeyModifiers.None or KeyModifiers.Shift && key is not (ConsoleKey and >= ConsoleKey.F1 and <= ConsoleKey.F24))
            || (host.Modifiers.IsCommand(pressed.Modifiers) && key.IsTextKey(pressed.Modifiers, host.Modifiers)));
        (Seq<(TTarget Target, Shortcut Keys)> fired, Seq<(TTarget Target, Shortcut.Pressed Next)> armed) =
            Shortcut.Advanced(match => reserved ? [] : bindings(match), pending.Filter(held => now < held.Due).Map(static held => held.Armed).IfNone([]),
                keys => keys.Struck(key, pressed.Modifiers, host.Modifiers));
        return fired switch {
            _ when holding.ContainsKey(key) || (pressed.Repeated && fired is [(_, Shortcut.Held), ..]) => (Option<TTarget>.None, Option<PendingChord<TTarget>>.None, holding),
            [(var target, Shortcut.Held), ..] => (Some(target), Option<PendingChord<TTarget>>.None, release(target).Fold(holding, (held, up) => held.AddOrUpdate(key, up))),
            [(var target, _), ..] => (Some(target), Option<PendingChord<TTarget>>.None, holding),
            [] when !armed.IsEmpty => (Option<TTarget>.None, Some(new PendingChord<TTarget>(armed, now + host.ChordDelay)), holding),
            [] => None,
        };
    }
}

internal static class HeldKeys {
    extension<T>(HashMap<KeyEquivalent, T> holding) {
        internal (HashMap<KeyEquivalent, T> Holding, Seq<T> Released) Released(bool all, Option<KeyEquivalent> key = default)
            => all ? ([], toSeq(holding.Values)) : key.Match(
                Some: lifted => (holding.Remove(lifted), holding.Find(lifted).ToSeq()),
                None: () => (holding, Seq<T>()));
    }
}
