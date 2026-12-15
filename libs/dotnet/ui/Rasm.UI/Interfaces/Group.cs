using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {

    // --- [DERIVATION]

    private static readonly ParameterExpression s_state = Expression.Parameter(typeof(TState));
    private static readonly Group<TState> s_expansion = Expanded(StateShape.Of<TState>());

    public static Seq<Group<TState>> Derived { get; } = Shaped(StateShape.Of<TState>());

    // --- [STATE]

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public bool Folded { get; init; }

    // --- [LIFTING]

    public Group<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => new(Rows.Map(Row<TOuter> (row) => row switch {
            Field<TState> field => field.Under(read, write),
            Command<TState> command => command.Under(read, write),
            Display<TState> display => new Display<TOuter>((outer, spot) => read(outer).Bind(state => display.View(state, spot))) {
                Name = display.Name, Help = display.Help, Icon = display.Icon, Keys = display.Keys, Arrangement = display.Arrangement,
                Shown = outer => read(outer).Exists(display.Shown),
            },
            Group<TState> group => group.Under(read, write),
        })) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            On = On.Map(on => on.Under(read, write)),
            Actions = Actions.Map(action => action.Under(read, write)),
            Folded = Folded,
        };

    // --- [SHAPES]

    private static Seq<Group<TState>> Shaped(StateShape shape)
        => shape switch {
            StateShape.Record { Members: var members }
                => Seq(new Group<TState>(members.Filter(static member => member.Shape is not StateShape.Record).Bind(Membered))).Filter(static group => !group.Rows.IsEmpty)
                + members.Filter(static member => member.Shape is StateShape.Record).Bind(Membered).Choose(static Option<Group<TState>> (row) => row switch {
                    Group<TState> group => group,
                    Field<TState> or Command<TState> or Display<TState> => None,
                }),
            StateShape.Cases { Instances: var instances } => [new Group<TState>(Rowed(new Field<TState, TState>(Property.Of<TState, TState>(static state => state) with {
                Domain = _ => new Domain<TState>.Offered(instances.Choose(static item => item is TState held ? Some(held) : None)),
            }), shape))],
            StateShape.Value or StateShape.Choice or StateShape.Sequence or StateShape.Optional => [new Group<TState>(Rowed(Of(static state => state), shape))],
        };

    private static Group<TState> Expanded(StateShape shape)
        => new((shape, typeof(TState)) switch {
            (StateShape.Record { Members: var members }, _) => members.Bind(Membered),
            (StateShape.Cases { Of: var cases }, _) => cases.Bind(static held => Dispatched(nameof(Cased), [held.Shape.Type], held.Name)),
            (StateShape.Optional { Of: var inner }, _) => Dispatched(nameof(Opened), [inner.Type]),
            (StateShape.Sequence, { IsGenericType: true } map)
                when map.GetGenericTypeDefinition() == typeof(HashMap<,>) && StateShape.Of(map.GetGenericArguments()[0]) is StateShape.Choice { Items: var keys }
                => Dispatched(nameof(Keyed), map.GetGenericArguments(), keys),
            (StateShape.Sequence or StateShape.Value or StateShape.Choice, _) => Seq<Row<TState>>(),
        });

    private static Seq<Row<TState>> Membered(StateShape.Member member)
        => member.Info.ToSeq().Bind(info => Dispatched(
            nameof(Accessed),
            [member.Shape.Type],
            Expression.Lambda(typeof(Func<,>).MakeGenericType(typeof(TState), member.Shape.Type), Expression.MakeMemberAccess(s_state, info), s_state),
            member.Shape));

    private static Seq<Row<TState>> Accessed<T>(Expression<Func<TState, T>> access, StateShape shape) where T : notnull => Rowed(Of(access), shape);

    private static Seq<Row<TState>> Rowed<T>(Field<TState, T> field, StateShape shape) where T : notnull {
        Group<TState> nested = Group<T>.s_expansion.Under<TState>(
            field.Member.Read,
            field.Member.Write.IfNone(() => (_, _) => FinFail<TState>(Fault.Of(UIReason.Derived, field.Member.Key))));
        return (shape, typeof(T)) switch {
            (StateShape.Record, _) => [nested with { Name = field.Member.Name, Help = field.Member.Help }],
            (StateShape.Sequence, { IsGenericType: true } listed) when listed.GetGenericTypeDefinition() == typeof(Seq<>)
                => Dispatched(nameof(Listed), listed.GetGenericArguments(), field.Member),
            (StateShape.Value or StateShape.Choice, _) => [field],
            (StateShape.Cases or StateShape.Optional or StateShape.Sequence, _) => Seq<Row<TState>>(field) + nested.Rows,
        };
    }

    // --- [CASES]

    private static Seq<Row<TState>> Listed<T>(object member) where T : notnull
        => member switch {
            Property<TState, Seq<T>> held => [new Items<TState, T>(held)],
            _ => [],
        };

    private static Seq<Row<TState>> Cased<TCase>(string name) where TCase : notnull, TState
        => Group<TCase>.s_expansion switch {
            { Rows.IsEmpty: false } expansion
                => [expansion.Under<TState>(static state => state is TCase held ? Some(held) : None, static (_, held) => FinSucc<TState>(held)) with { Name = name }],
            _ => [],
        };

    private static Seq<Row<TState>> Opened<TInner>() where TInner : notnull
        => new Group<TInner>(Group<TInner>.Derived.Bind(static group => group switch {
                { Name.IsSome: true } => Seq<Row<TInner>>(group),
            _ => group.Rows,
        }))
            .Under<TState>(
                static state => state switch {
                    Option<TInner> held => held,
                    TInner held => Some(held),
                    _ => None,
                },
                static (_, inner) => (Some(inner), inner) switch {
                    (TState made, _) => FinSucc(made),
                    (_, TState made) => FinSucc(made),
                    _ => FinFail<TState>(Fault.Of(UIReason.Derived, typeof(TState))),
                })
            .Rows;

    private static Seq<Row<TState>> Keyed<TKey, TValue>(Seq<(string Name, object Item)> keys) where TKey : notnull where TValue : notnull
        => keys.Choose(static entry => entry.Item is TKey held ? Some((entry.Name, Held: held)) : None)
            .Map(static Row<TState> (entry) => new Field<TState, TValue>(new Property<TState, TValue>(new Key.Named(entry.Name), entry.Name, state => state switch {
                HashMap<TKey, TValue> map => map.Find(entry.Held),
                _ => None,
            }) {
                Write = (state, value) => state switch {
                    HashMap<TKey, TValue> map when map.AddOrUpdate(entry.Held, value) is TState made => FinSucc(made),
                    _ => FinFail<TState>(Fault.Of(UIReason.Derived, entry.Name)),
                },
            }));

    private static Seq<Row<TState>> Dispatched(string method, Type[] types, params object[] arguments)
        => Optional(typeof(Group<TState>).GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static))
            .Bind(found => Optional(found.MakeGenericMethod(types).Invoke(null, arguments)))
            .Bind(static made => made switch {
                Seq<Row<TState>> rows => Some(rows),
                _ => None,
            })
            .IfNone(Seq<Row<TState>>());
}
