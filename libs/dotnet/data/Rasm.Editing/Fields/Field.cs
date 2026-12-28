using System.ComponentModel;
using Rasm.Editing.Properties;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }

    public Option<Group<TState>> Folded { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Option<(Command<TState> Command, Func<TState, bool> Active)> Action { get; init; }

    private protected sealed override Option<(string Name, Option<string> Help, Key Key)> Origin => (Property.Name, Property.Help, Property.Key);

    public override Seq<Row<TState>> Children
        => [.. Folded.ToSeq(), .. Actions, .. Action.Map(static action => action.Command).ToSeq()];

    public abstract TResult Read<TResult>(FieldReader<TState, TResult> reader);

    public abstract override Field<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope);

    [Description("The same field with the value it has in another state as its default")]
    public abstract Field<TState> Defaulted(Func<TState, TState> rest);

    internal abstract override Field<TState> Beneath<TRow>(Func<TRow, Option<TRow>> change);

    private protected TField Changed<TField, TRow>(TField field, Func<TRow, Option<TRow>> change) where TField : Field<TState> where TRow : Row
        => field with {
            Folded = Folded.Bind(group => group.Rewritten(change)),
            Actions = Actions.Rewritten(change),
            Action = Action.Bind(held => held.Command.Rewritten(change).Map(command => (command, held.Active))),
        };

    private protected TField Nested<TOuter, TField>(TField field, StateScope<TOuter, TState> scope)
        where TOuter : notnull where TField : Field<TOuter>
        => Lifted(field with {
            Folded = Folded.Map(group => group.Under(scope)),
            Actions = Actions.Map(action => action.Under(scope)),
            Action = Action.Map<(Command<TOuter>, Func<TOuter, bool>)>(action => (action.Command.Under(scope), outer => scope.Read(outer).Exists(action.Active))),
        }, scope);

    private protected Property<TOuter, T> Labeled<TOuter, T>(Property<TState, T> member, StateScope<TOuter, TState> scope) where TOuter : notnull where T : notnull
        => scope.Lift(member with { Name = Name.IfNone(member.Name), Help = Help });
}

public abstract record FieldReader<TState, TResult> where TState : notnull {
    public abstract TResult Read<T>(Field<TState, T> field) where T : notnull;

    public abstract TResult Read<T>(Items<TState, T> items) where T : notnull;
}

public sealed record Field<TState, T>(Property<TState, T> Member) : Field<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
    public Seq<(string Name, T Value)> Presets { get; init; }

    public override Property<TState> Property => Member;

    public override TResult Read<TResult>(FieldReader<TState, TResult> reader) => reader.Read(this);

    public override Field<TOuter, T> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Nested(new Field<TOuter, T>(Labeled(Member, scope)) {
            Face = Faced(Face, scope),
            Presets = Presets.Map(preset => (scope.Worded(preset.Name), preset.Value)),
        }, scope);

    public override Field<TState, T> Defaulted(Func<TState, TState> rest) => this with { Member = Member.Defaulted(rest) };

    internal override Field<TState, T> Beneath<TRow>(Func<TRow, Option<TRow>> change)
        => Changed(this, change) with { Face = (state, value) => Face(state, value).Rewritten(change) };
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    public Func<TState, T, bool> Holds { get; init; } = static (_, _) => true;
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
    public Option<Func<T, Key>> Identity { get; init; } = Item<T>.Identifier;

    [Description("States what a list reads of every item, in place of making each face to read it there")]
    public Option<Func<TState, T, IndexEntry>> Indexed { get; init; }

    [Description("How well each item answers a search made elsewhere. Matched items come first, best first, whatever words were typed")]
    public Option<Func<TState, T, Option<SearchMatch>>> Matched { get; init; }

    [Description("Opens what a fact speaks of, once a person presses it")]
    public Option<Func<TState, T, SearchFact, IO<Unit>>> Followed { get; init; }

    public Option<Field<TState>> Selected { get; init; }
    public Option<Command<TState>> Added { get; init; }
    public Option<Func<TState, T, float>> Weight { get; init; }
    public Option<Func<TState, Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<TState, T, IO<Unit>>> Activated { get; init; }
    public Option<Func<TState, T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<TState, HashSet<Key>, IO<Unit>>> Viewed { get; init; }

    [Description("Follows items a person carries out of the list, and answers whether they can land where the pointer is. Step comes as it moves, Commit where they are let go, Cancel when they are not")]
    public Option<Func<TState, Seq<T>, Func<EditPhase, IO<bool>>>> Carried { get; init; }

    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;

    public override Property<TState> Property => Member;

    public override Seq<Row<TState>> Children => [.. base.Children, .. Selected.ToSeq(), .. Added.ToSeq()];

    public override TResult Read<TResult>(FieldReader<TState, TResult> reader) => reader.Read(this);

    public override Items<TOuter, T> Under<TOuter>(StateScope<TOuter, TState> scope) {
        IO<TState> Owner(TOuter outer) => IO.lift(scope.Require(outer));
        Option<Func<TOuter, TInput, IO<Unit>>> Lift<TInput>(Option<Func<TState, TInput, IO<Unit>>> effect)
            => effect.Map<Func<TOuter, TInput, IO<Unit>>>(run => (outer, input) => Owner(outer).Bind(state => run(state, input)));
        return Nested(new Items<TOuter, T>(Labeled(Member, scope)) {
            Holds = (outer, item) => scope.Read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, scope),
            Identity = Identity,
            Indexed = Indexed.Map<Func<TOuter, T, IndexEntry>>(read => (outer, item) => scope.Read(outer).Map(state => read(state, item)).Map(entry => entry with {
                Texts = entry.Texts.Map(scope.Worded),
                Section = entry.Section.Map(scope.Worded),
            }).IfNone(static () => new IndexEntry([]))),
            Matched = Matched.Map<Func<TOuter, T, Option<SearchMatch>>>(read => (outer, item) => scope.Read(outer).Bind(state => read(state, item))),
            Followed = Followed.Map<Func<TOuter, T, SearchFact, IO<Unit>>>(follow => (outer, item, fact) => Owner(outer).Bind(state => follow(state, item, fact))),
            Weight = Weight.Map<Func<TOuter, T, float>>(weight => (outer, item) => scope.Read(outer).Map(state => weight(state, item)).IfNone(0f)),
            Hovered = Lift(Hovered),
            Activated = Lift(Activated),
            Renamed = Renamed.Map<Func<TOuter, T, Edit<string>, IO<Unit>>>(renamed => (outer, item, edit) => Owner(outer).Bind(state => renamed(state, item, edit))),
            Viewed = Lift(Viewed),
            Carried = Carried.Map<Func<TOuter, Seq<T>, Func<EditPhase, IO<bool>>>>(carry => (outer, items) =>
                scope.Read(outer).Map(state => carry(state, items)).IfNone(static () => static _ => IO.pure(value: false))),
            Selected = Selected.Map(field => field.Under(scope)),
            Added = Added.Map(command => command.Under(scope)),
            Ordered = Ordered,
            Removable = Removable,
        }, scope);
    }

    public override Items<TState, T> Defaulted(Func<TState, TState> rest) => this with { Member = Member.Defaulted(rest) };

    internal override Items<TState, T> Beneath<TRow>(Func<TRow, Option<TRow>> change)
        => Changed(this, change) with {
            Face = (state, item) => Face(state, item).Rewritten(change),
            Selected = Selected.Bind(field => field.Rewritten(change)),
            Added = Added.Bind(command => command.Rewritten(change)),
        };
}
