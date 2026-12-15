using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Media;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {

    // --- [FACE]

    public Option<string> Name { get; init; }
    public Option<string> Help { get; init; }
    public Option<Icon> Icon { get => field || Name.Bind(name => Media.Icon.Embedded(typeof(TState).Assembly, name).ToOption()); init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Key Key
        => this switch {
            Field<TState> field => field.Property.Key,
            Command<TState> or Display<TState> or Group<TState> => new Key.Named(Name.IfNone(string.Empty)),
        };

    // --- [FACTORIES]

    public static Field<TState, T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => new(Property.Of(member));

    public static Field<TState, T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TInner : notnull where T : notnull
        => new(Property.Of(outer, member));

    public static Items<TState, T> Each<T>(Expression<Func<TState, Seq<T>>> member) where T : notnull => new(Property.Of(member));

    public static Change<TState> Change(string name, Func<TState, Fin<TState>> change) => new(change) { Name = name };

    public static Effect<TState> Run(string name, Func<TState, Fin<IO<Unit>>> run) => new(run) { Name = name };

    public static Offer<TState, T> Choose<T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where T : notnull
        => new(offered, change) { Name = name };

    public static Display<TState> At<T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(scale.Fold(
            new Bound<T>(new Key.Named(name), name, reading(state, at), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, name))),
            static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };

    public static Display<TState> Show(string name, Func<TState, View> view) => new((state, _) => Some(view(state))) { Name = name };

    // --- [LIFTING]

    private protected static TRow Lifted<TOuter, TRow>(Row<TState> row, TRow lifted, Func<TOuter, Option<TState>> read) where TOuter : notnull where TRow : Row<TOuter>
        => (TRow)(((Row<TOuter>)lifted) with {
            Name = row.Name,
            Help = row.Help,
            Icon = row.Icon,
            Keys = row.Keys,
            Arrangement = row.Arrangement,
            Shown = outer => read(outer).Exists(row.Shown),
        });

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, Func<TOuter, Option<TState>> read) where TOuter : notnull where T : notnull
        => (outer, value) => read(outer).Map(state => face(state, value)).IfNone(() => Item<T>.Named(outer, value));
}

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }
    public Option<ControlForm> Control { get; init; }

    public abstract R Read<R>(FieldReader<TState, R> reader);

    internal abstract Field<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record FieldReader<TState, R> where TState : notnull {
    public abstract R Read<T>(Field<TState, T> field) where T : notnull;

    public abstract R Read<T>(Items<TState, T> items) where T : notnull;
}

public sealed record Field<TState, T>(Property<TState, T> Member) : Field<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Seq<(string Name, T Value)> Presets { get; init; }

    public override Property<TState> Property => Member;

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Field<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Lifted(this, new Field<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Face = Faced(Face, read),
            Presets = Presets,
        }, read);
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    private static readonly ParameterExpression s_item = Expression.Parameter(typeof(T));
    private static readonly Option<Func<T, Key>> s_identity = StateShape.Of<T>() switch {
        StateShape.Record { Members: var members } => Seq(new Key.Named("Id"), new Key.Named("Name"))
            .Choose(key => members.Find(member => member.Key == key))
            .Head
            .Bind(static member => member.Info)
            .Map(static info => Expression.Lambda<Func<T, object?>>(Expression.Convert(Expression.MakeMemberAccess(s_item, info), typeof(object)), s_item).Compile())
            .Map<Func<T, Key>>(static read => item => read(item) switch {
                Key key => key,
                var value => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{value}")),
            }),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
    };

    public Func<TState, T, bool> Holds { get; init; } = static (_, _) => true;
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Option<Func<T, Key>> Identity { get; init; } = s_identity;
    public Option<Field<TState>> Selected { get; init; }
    public Option<Command<TState>> Added { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;

    public override Property<TState> Property => Member;

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Items<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Lifted(this, new Items<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Holds = (outer, item) => read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, read),
            Identity = Identity,
            Selected = Selected.Map(field => field.Under(read, write)),
            Added = Added.Map(command => command.Under(read, write)),
            Ordered = Ordered,
            Removable = Removable,
        }, read);
}

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract R Read<R>(CommandReader<TState, R> reader);

    internal Command<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, Within(read, write) with { Emphasis = Emphasis }, read);

    private protected abstract Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record CommandReader<TState, R> where TState : notnull {
    public abstract R Read(Change<TState> change);

    public abstract R Read(Effect<TState> effect);

    public abstract R Read<T>(Offer<TState, T> offer) where T : notnull;
}

public sealed record Change<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Change<TOuter>(new Edit<TState>(EditPhase.Commit, Apply).In(read, write).Change);
}

public sealed record Effect<TState>(Func<TState, Fin<IO<Unit>>> Run) : Command<TState> where TState : notnull {
    public new Func<TState, Fin<IO<Unit>>> Run { get; init; } = Run;

    public override Func<TState, Fin<Unit>> Ready => state => Run(state).Map(static _ => unit);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Effect<TOuter>(outer => read(outer).ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(Run));
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state)
            .Map(item => Apply(state, item).Map(static _ => unit))
            .Fold(FinFail<Unit>(Fault.Of(UIReason.Missing, typeof(T))), static (held, next) => held | next);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Offer<TOuter, T>(
            outer => read(outer).ToSeq().Bind(Offered),
            (outer, item) => new Edit<TState>(EditPhase.Commit, state => Apply(state, item)).In(read, write).Change(outer)) {
            Face = Faced(Face, read),
        };
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull;

public readonly record struct Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {

    // --- [DERIVATION]

    private static readonly ParameterExpression s_state = Expression.Parameter(typeof(TState));
    private static readonly MethodInfo s_opened = ((Func<Opening, Seq<Row<TState>>>)Opened<object>).Method.GetGenericMethodDefinition();
    private static readonly Lazy<Seq<Group<TState>>> s_derived = new(static () => Grouped(StateShape.Of<TState>()));

    public static Seq<Group<TState>> Derived => s_derived.Value;

    // --- [STATE]

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public bool Folded { get; init; }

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
        }, read);

    // --- [SHAPES]

    private static Seq<Group<TState>> Grouped(StateShape shape)
        => shape switch {
            StateShape.Record { Members: var members }
                => Seq(new Group<TState>(members.Filter(static member => member.Shape is not StateShape.Record).Bind(Membered([typeof(TState)]))))
                        .Filter(static group => !group.Rows.IsEmpty)
                    + members.Filter(static member => member.Shape is StateShape.Record).Bind(Membered([typeof(TState)])).Choose(static row => row switch {
                        Group<TState> group => Some(group),
                        Field<TState> or Command<TState> or Display<TState> => None,
                    }),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => [new Group<TState>(Whole(shape, []))],
        };

    private static Seq<Row<TState>> Whole(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record => Expanded(shape, path),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => Rowed(Rooted(shape), shape, path),
        };

    private static Field<TState, TState> Rooted(StateShape shape)
        => (shape switch {
            StateShape.Choice { Items: var items } => Some(items.Map(static item => item.Item)),
            StateShape.Cases { Instances: var instances } => Some(instances),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional => None,
        })
            .Map(static items => new Domain<TState>.Offered(items.Choose(static item => item is TState held ? Some(held) : None)))
            .Fold(Of(static state => state), static (field, offered) => field with { Member = field.Member with { Domain = _ => offered } });

    private static Seq<Row<TState>> Expanded(StateShape shape, Seq<Type> path)
        => path.Exists(static seen => seen == typeof(TState)) ? [] : Spread(shape, path.Add(typeof(TState)));

    private static Seq<Row<TState>> Spread(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record { Members: var members } => members.Bind(Membered(path)),
            StateShape.Cases { Of: var cases } => cases.Bind(held => Open(held.Shape.Type, new Opening.Case(held.Name, held.Shape, path))),
            StateShape.Optional { Of: var inner } => Open(inner.Type, new Opening.Inner(inner, path)),
            StateShape.Sequence => typeof(TState) switch {
                { IsConstructedGenericType: true, GenericTypeArguments: [var key, var value] } map
                    when map.GetGenericTypeDefinition() is var definition
                        && (definition == typeof(HashMap<,>) || definition == typeof(Map<,>))
                        && StateShape.Of(key) is StateShape.Choice { Items: var keys }
                    => Open(key, new Opening.Keyed(value, keys)),
                _ => [],
            },
            StateShape.Value or StateShape.Choice => [],
        };

    private static Func<StateShape.Member, Seq<Row<TState>>> Membered(Seq<Type> path)
        => member => member.Info.ToSeq().Bind(info => Open(member.Shape.Type, new Opening.Member(info, member.Shape, path)));

    private static Seq<Row<TState>> Rowed<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => shape switch {
            StateShape.Record => [Nested(field, shape, path) with { Name = field.Member.Name, Help = field.Member.Help }],
            StateShape.Sequence { Element.Type: var element } => Open(element, new Opening.Listed(field.Member)) switch {
                { IsEmpty: true } => [field, .. Nested(field, shape, path).Rows],
                var items => items,
            },
            StateShape.Value or StateShape.Choice => [field],
            StateShape.Cases or StateShape.Optional => [field, .. Nested(field, shape, path).Rows],
        };

    private static Group<TState> Nested<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => new Group<T>(Group<T>.Expanded(shape, path)).Under(field.Member.Read, field.Member.Write.IfNone(() => (_, _) => Fault.Of(UIReason.Derived, field.Member.Key)));

    // --- [OPENINGS]

    private static Seq<Row<TState>> Open(Type type, Opening opening)
        => s_opened.MakeGenericMethod(type).Invoke(null, [opening]) switch {
            Seq<Row<TState>> rows => rows,
            _ => [],
        };

    private static Seq<Row<TState>> Opened<T>(Opening opening) where T : notnull => opening.Read<T>();

    private abstract record Opening {
        internal abstract Seq<Row<TState>> Read<T>() where T : notnull;

        internal sealed record Member(MemberInfo Info, StateShape Shape, Seq<Type> Path) : Opening {
            internal override Seq<Row<TState>> Read<T>() => Rowed(Of(Expression.Lambda<Func<TState, T>>(Expression.MakeMemberAccess(s_state, Info), s_state)), Shape, Path);
        }

        internal sealed record Listed(Property<TState> Member) : Opening {
            internal override Seq<Row<TState>> Read<T>()
                => Member switch {
                    Property<TState, Seq<T>> held => [new Items<TState, T>(held)],
                    _ => [],
                };
        }

        internal sealed record Case(string Name, StateShape Shape, Seq<Type> Path) : Opening {
            internal override Seq<Row<TState>> Read<T>()
                => Group<T>.Expanded(Shape, Path) switch {
                    { IsEmpty: true } => [],
                    var rows => [new Group<T>(rows).Under<TState>(
                        static state => state switch {
                            T held => Some(held),
                            _ => None,
                        },
                        static (_, held) => held switch {
                            TState made => FinSucc(made),
                            _ => Fault.Of(UIReason.Derived, typeof(TState)),
                        }) with { Name = Name }],
                };
        }

        internal sealed record Inner(StateShape Shape, Seq<Type> Path) : Opening {
            internal override Seq<Row<TState>> Read<T>()
                => new Group<T>(Group<T>.Whole(Shape, Path)).Under<TState>(
                    static state => state switch {
                        Option<T> held => held,
                        T held => Some(held),
                        _ => None,
                    },
                    static (_, inner) => (Some(inner), inner) switch {
                        (TState made, _) => FinSucc(made),
                        (_, TState made) => FinSucc(made),
                        _ => Fault.Of(UIReason.Derived, typeof(TState)),
                    }).Rows;
        }

        internal sealed record Keyed(Type Value, Seq<(string Name, object Item)> Items) : Opening {
            internal override Seq<Row<TState>> Read<T>() => Open(Value, new Entries<T>(Items.Choose(static item => item.Item is T key ? Some((item.Name, Key: key)) : None)));
        }

        internal sealed record Entries<TKey>(Seq<(string Name, TKey Key)> Keys) : Opening where TKey : notnull {
            internal override Seq<Row<TState>> Read<T>()
                => Keys.Map(static Row<TState> (entry) => new Field<TState, T>(new Property<TState, T>(new Key.Named(entry.Name), entry.Name, state => state switch {
                    HashMap<TKey, T> map => map.Find(entry.Key),
                    Map<TKey, T> map => map.Find(entry.Key),
                    _ => None,
                }) {
                    Write = (state, value) => state switch {
                        HashMap<TKey, T> map when map.AddOrUpdate(entry.Key, value) is TState made => FinSucc(made),
                        Map<TKey, T> map when map.AddOrUpdate(entry.Key, value) is TState made => FinSucc(made),
                        _ => Fault.Of(UIReason.Derived, entry.Name),
                    },
                }));
        }
    }
}
