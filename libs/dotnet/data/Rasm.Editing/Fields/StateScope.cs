using System.Globalization;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StateScope<TOuter, TState>(Func<TOuter, Option<TState>> Read) where TOuter : notnull where TState : notnull {
    public Option<Func<TOuter, TState, Fin<TOuter>>> Write { get; init; }
    public Option<Key> Key { get; init; }
    public Option<(Messages Messages, CultureInfo Culture)> Language { get; init; }
    internal Option<Func<TOuter, Option<Scale>>> Measure { get; init; }

    public Fin<TOuter> Written(TOuter outer, TState state) => Writer.Bind(write => write(outer, state));

    public Fin<TOuter> Changed(TOuter outer, Func<TState, Fin<TState>> change)
        => Writer.Bind(write => Require(outer).Bind(change).Bind(state => write(outer, state)));

    public StateScope<TParent, TState> Under<TParent>(StateScope<TParent, TOuter> parent) where TParent : notnull
        => new(outer => parent.Read(outer).Bind(Read)) {
            Key = Key.Map(parent.Qualify) || parent.Key,
            Language = Language || parent.Language,
            Measure = Measure.Map<Func<TParent, Option<Scale>>>(measure => outer => parent.Read(outer).Bind(measure)) || (Key.IsNone ? parent.Measure : None),
            Write = parent.Write.Bind(_ => Write.Map<Func<TParent, TState, Fin<TParent>>>(write => (outer, next) => parent.Changed(outer, state => write(state, next)))),
        };

    public Property<TOuter, T> Lift<T>(Property<TState, T> member) where T : notnull {
        Property<TOuter, T> lifted = member.Under(Read, Written);
        return lifted with {
            Key = Qualify(member.Key),
            Name = Worded(member.Name),
            Help = member.Help.Map(Worded),
            Write = Write.Bind(_ => lifted.Write),
            Domain = member.Key is Key.Path { Segments.IsEmpty: true }
                ? outer => Measure.Bind(measure => measure(outer)).Map<Domain<T>>(static scale => new Domain<T>.Measured(scale)).IfNone(() => lifted.Domain(outer))
                : lifted.Domain,
        };
    }

    public Snapshot<TState> In(Snapshot<TOuter> snapshot) {
        Snapshot<TState> inner = snapshot.In(Read, Written);
        Snapshot<TState> keyed = Key.Match(Some: owner => inner with {
            Edited = Lift(inner.Edited),
            Staging = inner.Staging.Map(Lift),
            Refused = toHashMap(toSeq(inner.Refused.AsIterable()).Choose(entry => Relative(entry.Key, owner).Map(key => (key, entry.Value)))),
            Hovered = inner.Hovered.Bind(key => Relative(key, owner)),
            Held = inner.Held.Bind(key => Relative(key, owner)),
            Locked = toHashSet(toSeq(inner.Locked).Choose(key => owner.Within(key) ? Some<Key>(new Key.Path([])) : Relative(key, owner))),
        }, None: () => inner);
        return Write.IsSome ? keyed : keyed with {
            Edited = (property, _) => IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, Qualify(property.Key))),
            Locked = [new Key.Path([])],
        };

        Func<Property<TState>, Edit<TState>, TResult> Lift<TResult>(Func<Property<TState>, Edit<TState>, TResult> edit)
            => (property, change) => edit(property with { Key = Qualify(property.Key) }, change with { Fields = change.Fields.Map(Qualify) });
    }

    public Key Qualify(Key key) => Key.Map(owner => key is Key.Path { Segments.IsEmpty: true } ? owner : key.Under(owner)).IfNone(key);

    public string Worded(string text) => Language.Map(held => held.Messages.Localized(held.Culture, text)).IfNone(text);

    private static Option<Key> Relative(Key key, Key owner)
        => key.Within(owner) ? Some(Property.Keyed(new Key.Path([key]).Segments.Skip(new Key.Path([owner]).Segments.Count))) : None;

    internal Fin<TState> Require(TOuter outer) => Read(outer).Match<Fin<TState>>(static state => state, () => Fault.Of(EditingReason.Missing, Subject));

    private Fin<Func<TOuter, TState, Fin<TOuter>>> Writer
        => Write.Match<Fin<Func<TOuter, TState, Fin<TOuter>>>>(static write => write, () => Fault.Of(EditingReason.ReadOnly, Subject));

    private object Subject => Key.Map<object>(static key => key).IfNone(typeof(TState));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateScope {
    public static StateScope<TOuter, TState> Of<TOuter, TState>(Property<TOuter, TState> owner) where TOuter : notnull where TState : notnull
        => new(owner.Read) { Key = owner.Key, Write = owner.Write.Map<Func<TOuter, TState, Fin<TOuter>>>(_ => owner.Written), Measure = Some<Func<TOuter, Option<Scale>>>(owner.Measure) };

    public static StateScope<TOuter, TState> Optional<TOuter, TState>(Property<TOuter, Option<TState>> owner) where TOuter : notnull where TState : notnull
        => new(outer => owner.Read(outer).Flatten()) {
            Key = owner.Key,
            Write = owner.Write.Map<Func<TOuter, TState, Fin<TOuter>>>(_ => (outer, next) => owner.Written(outer, Some(next))),
        };

    public static StateScope<TState, TState> Localized<TState>(Messages messages, CultureInfo culture) where TState : notnull
        => new(static state => Some(state)) { Write = Some<Func<TState, TState, Fin<TState>>>(static (_, next) => next), Language = (messages, culture) };
}
