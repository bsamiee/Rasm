using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {

    // --- [DERIVATION]

    internal static readonly Lazy<Seq<Group<TState>>> s_shaped = new(static () => Grouped(StateShape.Of<TState>()));
    internal static readonly Lazy<Seq<Group<TState>>> s_opened = new(static () => StateShape.Of<TState>() switch {
        StateShape.Record => s_shaped.Value,
        (StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe) and var shape
            => Seq(new Group<TState>(Expanded(shape, []))).Filter(static group => !group.Rows.IsEmpty),
    });

    // --- [STATE]

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Option<string> Template { get; init; }
    public Func<TState, Seq<(string Name, MessageValue Value)>> Args { get; init; } = static _ => [];
    public bool Folded { get; init; }
    public Func<Snapshot<TState>, SessionView, SolvedTheme, Bound<string>, Seq<Row<TState>>> Content { get; init; } = static (_, _, _, _) => [];

    // --- [LIFTING]

    public Group<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, new Group<TOuter>(Rows.Map(Row<TOuter> (row) => row switch {
            Field<TState> field => field.Under(read, write),
            Command<TState> command => command.Under(read, write),
            Display<TState> display => Lifted(display, new Display<TOuter>((outer, spot) => read(outer).Bind(state => display.View(state, spot))), read),
            Group<TState> group => group.Under(read, write),
        })) {
            On = On.Map(on => on.Under(read, write)),
            Actions = Actions.Map(action => action.Under(read, write)),
            Folded = Folded,
            Content = (snapshot, session, theme, query) => new Group<TState>(Content(
                new Snapshot<TState>(snapshot.Targets.Choose(read), (property, edit) => snapshot.Edited(property.Under(read, write), edit.In(read, write))) {
                    Default = snapshot.Default.Bind(read), Committed = snapshot.Committed.Map(targets => targets.Choose(read)),
                    Refused = snapshot.Refused, Hovered = snapshot.Hovered,
                    Held = snapshot.Held, Locked = snapshot.Locked, Format = snapshot.Format,
                }, session, theme, query)).Under(read, write).Rows,
            Template = Template,
            Args = outer => read(outer).Map(Args).IfNone([]),
        }, read);

    // --- [SHAPES]

    private static Seq<Group<TState>> Grouped(StateShape shape)
        => shape switch {
            StateShape.Record { Members: var members } => Groups(members),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [new Group<TState>(Whole(shape, []))],
        };

    private static Seq<Group<TState>> Groups(Seq<StateMember> members) {
        (Seq<StateMember> records, Seq<StateMember> values) = members.Partition(static member => member.Shape is StateShape.Record);
        Func<StateMember, Seq<Row<TState>>> opened = Membered([typeof(TState)]);
        return Seq(new Group<TState>(values.Bind(opened))).Filter(static group => !group.Rows.IsEmpty)
            + toSeq(records.Bind(opened).OfType<Group<TState>>());
    }

    private static Seq<Row<TState>> Whole(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record => Expanded(shape, path),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                or StateShape.Maybe => Rowed(Row.Of<TState, TState>(static state => state), shape, path),
        };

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
            StateShape.Record { Lead: { IsSome: true } lead, Members: var members }
                => lead.ToSeq().Bind(held => held.Shape.Read(new Opening.Led(field.Member.Key, held.Key, members.Filter(member => member.Key != held.Key), path))),
            StateShape.Record => [Nested(field, shape, path) with { Name = field.Member.Name, Help = field.Member.Help }],
            StateShape.Sequence { Element: var element } => element.Read(new Opening.Listed(field.Member)) switch {
                { IsEmpty: true } => [field, .. Nested(field, shape, path).Rows],
                var items => items,
            },
            StateShape.Value or StateShape.Choice => [field],
            StateShape.Cases or StateShape.Mapping or StateShape.Maybe => [field, .. Nested(field, shape, path).Rows],
        };

    private static Group<TState> Nested<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => new Group<T>(Group<T>.Expanded(shape, path)).Under(field.Member.Read, field.Member.Write.IfNone(() => (_, _) => Fault.Of(SkiaReason.Derived, field.Member.Key)));

    // --- [OPENINGS]

    private abstract record Opening : IShapeReader<Seq<Row<TState>>> {
        public abstract Seq<Row<TState>> Read<T>() where T : notnull;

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
            public override Seq<Row<TState>> Read<T>()
                => Group<T>.Expanded(Choices.Variants[Index].Shape, Path) switch {
                    { IsEmpty: true } => [],
                    var rows => [new Group<T>(rows).Under<TState>(
                        state => Choices.Unmarshal(state).Bind(row => row.Index == Index && row.Payload is T held ? Some(held) : None),
                        (_, held) => Choices.Marshal(Index, held).Bind(static payload => payload is TState state ? Some(state) : None)
                            .ToFin(Fault.Of(SkiaReason.Derived, Choices.Type))) with { Name = Choices.Variants[Index].Name }],
                };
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
                        _ => Fault.Of(SkiaReason.Derived, typeof(TState)),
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
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Group {
    public static Seq<Group<TState>> Derived<TState>() where TState : notnull => Group<TState>.s_shaped.Value;
}
