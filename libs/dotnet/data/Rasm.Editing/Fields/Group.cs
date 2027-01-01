using System.ComponentModel;
using System.Reflection;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {
    private abstract record Opening : IShapeReader<Seq<Row<TState>>> {
        internal sealed record Member(Key Key, StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>() => Rowed(new Field<TState, T>(Property.Of<TState, T>(Key)), Shape, Path);
        }

        internal sealed record Led(Key Outer, Key Lead, Seq<StateMember> Rest, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => [new Field<TState, T>(Property.Of<TState, T>(Outer, Lead)) {
                    Folded = Some(new Group<TState>(Rest.Bind(member => member.Shape.Read(new Member(member.Key.Under(Outer), member.Shape, Path)))))
                        .Filter(static group => !group.Rows.IsEmpty),
                }];
        }

        internal sealed record Listed(Property<TState> Source) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => Source switch {
                    Property<TState, Seq<T>> held => [new Items<TState, T>(held)],
                    _ => [],
                };
        }

        internal sealed record Case(StateShape.Cases Choices, int Index, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>() {
                Key key = new Key.Ordinal((uint)Index);
                (string name, _, StateShape shape) = Choices.Variants[Index];
                Seq<Row<T>> rows = Group<T>.Whole(shape, Path);
                return rows.IsEmpty ? [] : [new Group<T>(rows).Under(new StateScope<TState, T>(
                    state => Choices.Unmarshal(state).Bind(row => row.Index == Index && row.Payload is T held ? Some(held) : None)) {
                    Key = key,
                    Write = Some<Func<TState, T, Fin<TState>>>((_, held) => Choices.Marshal(Index, held).Bind(static payload => payload is TState state ? Some(state) : None)
                        .ToFin(Fault.Of(EditingReason.Unfit, Choices.Type))),
                }) with { Name = name, Key = key }];
            }
        }

        internal sealed record Inner(StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => new Group<T>(Group<T>.Whole(Shape, Path)).Under<TState>(
                    static state => state switch {
                        Option<T> held => held,
                        T held => Some(held),
                        _ => None,
                    },
                    static (_, inner) => (Some(inner), inner) switch {
                        (TState made, _) => made,
                        (_, TState made) => made,
                        _ => Fault.Of(EditingReason.Unfit, typeof(TState)),
                    }).Rows;
        }

        internal sealed record Keyed(Indexed Indexed, StateShape Value, Seq<(string Name, string Identifier, object Item)> Items) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => Value.Read(new Entries<T>(Indexed, Items.Choose(static item => item.Item is T key ? Some((item.Name, item.Identifier, Key: key)) : None)));
        }

        internal sealed record Entries<TKey>(Indexed Indexed, Seq<(string Name, string Identifier, TKey Key)> Keys) : Opening where TKey : notnull {
            public override Seq<Row<TState>> Read<T>()
                => Indexed is DictionaryForm<TState, TKey, T> typed
                    ? Keys.Map(Row<TState> (entry) => new Field<TState, T>(new Property<TState, T>(new Key.Named(entry.Identifier), entry.Name, state => typed.Find(state, entry.Key)) {
                        Write = typed.Put.Map<Func<TState, T, Fin<TState>>>(put => (state, value) => put(state, entry.Key, value)),
                    }))
                    : [];
        }

        public abstract Seq<Row<TState>> Read<T>() where T : notnull;
    }

    private static readonly Func<Snapshot<TState>, Bound<string>, Seq<Row<TState>>> s_empty = static (_, _) => [];

    internal static readonly Lazy<Seq<Group<TState>>> s_shaped = new(static () => {
        StateShape shape = StateShape.Of<TState>();
        return shape is StateShape.Record { Members: var members } ? Groups(members) : [new Group<TState>(Whole(shape, []))];
    });

    internal static readonly Lazy<Seq<Group<TState>>> s_opened = new(static () => {
        StateShape shape = StateShape.Of<TState>();
        return shape is StateShape.Record ? s_shaped.Value : Seq(new Group<TState>(Expanded(shape, []))).Filter(static group => !group.Rows.IsEmpty);
    });

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Option<string> Template { get; init; }
    public Messages Messages { get; init; } = Messages.Of(typeof(TState).Assembly);
    public Func<TState, Seq<(string Name, MessageValue Value)>> Args { get; init; } = static _ => [];
    public bool Folded { get; init; }
    public Func<Snapshot<TState>, Bound<string>, Seq<Row<TState>>> Content { get; init; } = s_empty;

    public override Seq<Row<TState>> Children => [.. Rows, .. On.ToSeq(), .. Actions];

    // --- [SCOPES]

    public Group<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Under(new StateScope<TOuter, TState>(read) { Write = write });

    public Group<TOuter> Under<TOuter>(Property<TOuter, TState> owner) where TOuter : notnull => Under(StateScope.Of(owner));

    public override Group<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Group<TOuter>(Rows.Map(row => row.Under(scope))) {
            On = On.Map(on => on.Under(scope)),
            Actions = Actions.Map(action => action.Under(scope)),
            Folded = Folded,
            Content = ReferenceEquals(Content, s_empty)
                ? Group<TOuter>.s_empty
                : (snapshot, query) => Content(scope.In(snapshot), query).Map(row => row.Under(scope)),
            Template = Template,
            Messages = scope.Language.Map(held => held.Messages | Messages).IfNone(Messages),
            Args = outer => scope.Read(outer).Map(Args).IfNone([]),
        }, scope);

    internal override Group<TState> Beneath<TRow>(Func<TRow, Option<TRow>> change)
        => this with {
            Rows = Rows.Rewritten(change),
            On = On.Bind(on => on.Rewritten(change)),
            Actions = Actions.Rewritten(change),
            Content = ReferenceEquals(Content, s_empty) ? Content : (snapshot, query) => Content(snapshot, query).Rewritten(change),
        };

    // --- [SHAPES]

    private static Seq<Group<TState>> Groups(Seq<StateMember> members) {
        (Seq<StateMember> records, Seq<StateMember> values) = members.Partition(static member => member.Shape is StateShape.Record { Lead.IsNone: true, Naming.IsNone: true });
        Func<StateMember, Seq<Row<TState>>> opened = Membered([typeof(TState)]);
        return Seq(new Group<TState>(values.Bind(opened))).Filter(static group => !group.Rows.IsEmpty)
            + toSeq(records.Bind(opened).OfType<Group<TState>>());
    }

    private static Seq<Row<TState>> Whole(StateShape shape, Seq<Type> path)
        => shape is StateShape.Record ? Expanded(shape, path) : Rowed(Of<TState, TState>(static state => state), shape, path);

    private static Seq<Row<TState>> Expanded(StateShape shape, Seq<Type> path) => path.Exists(static seen => seen == typeof(TState)) ? [] : Spread(shape, path.Add(typeof(TState)));

    private static Seq<Row<TState>> Spread(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record { Members: var members } => members.Bind(Membered(path)),
            StateShape.Cases choices => choices.Variants.Map((held, index) => held.Shape.Read(new Opening.Case(choices, index, path))).Flatten(),
            StateShape.Maybe { Inner: var inner } => inner.Read(new Opening.Inner(inner, path)),
            StateShape.Mapping {
                Index: StateShape.Choice { Items: var keys } chosen, Element: var element,
                Indexed: var indexed,
            } => chosen.Read(new Opening.Keyed(indexed, element, keys)),
            StateShape.Value or StateShape.Choice or StateShape.Sequence or StateShape.Mapping => [],
        };

    private static Func<StateMember, Seq<Row<TState>>> Membered(Seq<Type> path) => member => member.Shape.Read(new Opening.Member(member.Key, member.Shape, path));

    private static Seq<Row<TState>> Rowed<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => shape switch {
            _ when DrivenValues.InnerShape(typeof(T)).IsSome || typeof(T).GetCustomAttribute<ImmutableObjectAttribute>() is { Immutable: true } => [field],
            StateShape.Record { Lead: { IsSome: true } lead, Members: var members }
                => lead.ToSeq().Bind(held => held.Shape.Read(new Opening.Led(field.Member.Key, held.Key, members.Filter(member => member.Key != held.Key), path))),
            { Naming.IsSome: true } => [field with { Folded = Some(Nested(field, shape, path)).Filter(static group => !group.Rows.IsEmpty) }],
            StateShape.Record => [Nested(field, shape, path) with { Key = field.Key, Name = field.Name, Help = field.Help, Appearance = field.Appearance }],
            StateShape.Sequence { Element: var element } => element.Read(new Opening.Listed(field.Member)) switch {
                { IsEmpty: true } => [field, .. Nested(field, shape, path).Rows],
                var items => items,
            },
            StateShape.Value or StateShape.Choice => [field],
            StateShape.Cases or StateShape.Mapping or StateShape.Maybe => [field, .. Nested(field, shape, path).Rows],
        };

    private static Group<TState> Nested<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull {
        StateScope<TState, T> scope = StateScope.Of(field.Member);
        return new Group<T>(Group<T>.Expanded(shape, path)).Under(shape is StateShape.Maybe { Inner: not StateShape.Record }
            ? scope with { Key = new Key.Slot(nameof(StateShape.Maybe.Inner)).Under(field.Member.Key) }
            : scope);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Group {
    public static Seq<Group<TState>> Derived<TState>() where TState : notnull => Group<TState>.s_shaped.Value;
    public static Seq<Group<TState>> Opened<TState>() where TState : notnull => Group<TState>.s_opened.Value;

    extension<TSlot>(TSlot row) where TSlot : Row {
        public Option<TSlot> Rewritten<TRow>(Func<TRow, Option<TRow>> change) where TRow : Row
            => row.Beneath(change) switch {
                TSlot kept and TRow found => change(found).Map(next => next is TSlot fitting ? fitting : kept),
                TSlot kept => kept,
                _ => row,
            };
    }

    extension<TSlot>(Seq<TSlot> rows) where TSlot : Row {
        public Seq<TSlot> Rewritten<TRow>(Func<TRow, Option<TRow>> change) where TRow : Row => rows.Choose(row => row.Rewritten(change)).Strict();
    }
}
