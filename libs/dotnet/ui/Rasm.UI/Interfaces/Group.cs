using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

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

    internal static TRow Lifted<TOuter, TRow>(Row<TState> row, TRow lifted, Func<TOuter, Option<TState>> read) where TOuter : notnull where TRow : Row<TOuter>
        => (TRow)(((Row<TOuter>)lifted) with {
            Name = row.Name,
            Help = row.Help,
            Icon = row.Icon,
            Keys = row.Keys,
            Arrangement = row.Arrangement,
            Shown = outer => read(outer).Exists(row.Shown),
        });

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
