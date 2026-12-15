using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static Seq<Property<TState>> Leaves { get; } = Property.Leaves<TState>(StateShape.Of<TState>(), []);

    public Option<string> Help { get; init; }

    public abstract Seq<TState> Across(TState state, int count);
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    internal static readonly AtomHashMap<Key, Property<TState, T>> s_kept = AtomHashMap<Key, Property<TState, T>>();

    internal Property(Key key, string name, Func<TState, Option<T>> read) : base(key, name) => Read = read;

    public Func<TState, Option<T>> Read { get; }
    public Option<Func<TState, T, Fin<TState>>> Write { get; init; }
    public Func<TState, Domain<T>> Domain { get; init; } = static _ => new Domain<T>.Any();
    public Option<Func<TState, T>> Default { get; init; }

    public Bound<T> In(Snapshot<TState> state) {
        Seq<Option<T>> held = state.Targets.Map(Read).Distinct().Strict();
        return new(
            Key, Name,
            held.Count switch {
                1 => held.Head.Bind(static value => value),
                _ => None,
            },
            edit => Write.Map(write => state.Edited(this, edit.In(Read, write))).IfNone(() => IO.fail<Unit>(Fault.Of(UIReason.Derived, Key)))) {
            Help = Help,
            Settable = Write.IsSome,
            Mixed = held.Count > 1,
            Refused = state.Refused.Find(Key),
            Format = state.Format,
            Domain = state.Targets.Head.Map(Domain).IfNone(() => new Domain<T>.Any()),
            Default = state.Default.Bind(Read) || state.Targets.Head.Filter(target => Read(target).IsSome).Bind(target => Default.Map(rest => rest(target))),
        };
    }

    public Property<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => new(Key, Name, outer => read(outer).Bind(Read)) {
            Help = Help,
            Write = Write.Map<Func<TOuter, T, Fin<TOuter>>>(own => (outer, value) =>
                read(outer).ToFin(Fault.Of(UIReason.Missing, Key)).Bind(state => own(state, value)).Bind(next => write(outer, next))),
            Domain = outer => read(outer).Map(Domain).IfNone(() => new Domain<T>.Any()),
            Default = Default.Map<Func<TOuter, T>>(own => outer => read(outer).Map(own).ToFin(Fault.Of(UIReason.Missing, Key)).ThrowIfFail()),
        };

    public override Seq<TState> Across(TState state, int count)
        => Write.ToSeq().Bind(write => Domain(state).Spread(count).Choose(value => write(state, value).ToOption()));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Property {
    private static readonly MethodInfo s_of = ((Func<Expression<Func<object, object>>, Property<object, object>>)Of<object, object>).Method.GetGenericMethodDefinition();
    private static readonly Seq<Scale> s_presets = [Scale.Free, Scale.Count, Scale.Percent, Scale.Length, Scale.Angle];

    // --- [MEMBERS]

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull {
        Seq<MemberExpression> chain = Chain(member.Body);
        return Property<TState, T>.s_kept.FindOrAdd(Keyed(chain), () => Made(member, chain));
    }

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>> write) where TState : notnull where T : notnull
        => Of(member) with { Write = write };

    public static Property<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull {
        Property<TState, Option<TInner>> held = Of(outer);
        Property<TState, T> lifted = Of(member).Under<TState>(
            state => held.Read(state).Bind(static inner => inner),
            (state, next) => held.Write.ToFin(Fault.Of(UIReason.Derived, held.Key)).Bind(write => write(state, Some(next))));
        return lifted with { Key = lifted.Key.Under(held.Key), Write = held.Write.Bind(_ => lifted.Write) };
    }

    public static Seq<Property<TState>> Derived<TState>() where TState : notnull => Property<TState>.Leaves;

    internal static Key Keyed(LambdaExpression member) => Keyed(Chain(member.Body));

    internal static Seq<Property<TState>> Leaves<TState>(StateShape shape, Seq<MemberInfo> chain) where TState : notnull
        => shape switch {
            StateShape.Record { Members: var members } => members.Bind(member => member.Info.ToSeq().Bind(info => member.Shape switch {
                StateShape.Record => Leaves<TState>(member.Shape, chain.Add(info)),
                StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => Leaf<TState>(chain.Add(info), member.Shape.Type),
            })),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => [],
        };

    // --- [CHAINS]

    private static Seq<MemberExpression> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner } link => Chain(owner).Add(link),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            ParameterExpression => [],
            _ => Fault.Of(UIReason.Derived, body).Throw<Seq<MemberExpression>>(),
        };

    private static Key Keyed(Seq<MemberExpression> chain)
        => chain.Map<Key>(static link => new Key.Named(link.Member.Name)) switch {
            { Count: 1 } names => names[0],
            var names => new Key.Path(names),
        };

    private static Seq<Property<TState>> Leaf<TState>(Seq<MemberInfo> chain, Type type) where TState : notnull {
        ParameterExpression state = Expression.Parameter(typeof(TState));
        LambdaExpression member = Expression.Lambda(typeof(Func<,>).MakeGenericType(typeof(TState), type), chain.Fold<Expression>(state, Expression.MakeMemberAccess), state);
        return (s_of.MakeGenericMethod(typeof(TState), type).Invoke(null, [member]) is Property<TState> property ? Some(property) : None).ToSeq();
    }

    private static Seq<(Type Type, Func<TState, Option<object>> Read)> Owners<TState>(ParameterExpression state, Seq<MemberExpression> chain) where TState : notnull
        => Seq<(Type Type, Func<TState, Option<object>> Read)>((typeof(TState), static owner => Some<object>(owner)))
            + chain.Init
                .Map(link => (link.Type, Read: Expression.Lambda<Func<TState, object?>>(Expression.Convert(link, typeof(object)), state).Compile()))
                .Map<(Type Type, Func<TState, Option<object>> Read)>(static held => (held.Type, owner => Optional(held.Read(owner))));

    // --- [FACTS]

    private static Property<TState, T> Made<TState, T>(Expression<Func<TState, T>> member, Seq<MemberExpression> chain) where TState : notnull where T : notnull {
        Key key = Keyed(chain);
        Func<TState, T> read = member.Compile();
        Seq<(Type Type, Func<TState, Option<object>> Read)> owners = Owners<TState>(member.Parameters[0], chain);
        Option<Seq<StateShape.Member>> facts = Facts(typeof(TState), chain);
        Option<StateShape.Member> last = facts.Bind(static held => held.Last);
        Option<Func<TState, Option<Domain<T>>>> ruled = Ruled<TState, T>(chain, owners);
        Domain<T> typical = last.Map(Typical<T>).IfNone(() => new Domain<T>.Any());
        return new(key, last.Map(static held => held.Name).IfNone(() => chain.Last.Map(static link => StateShape.Worded(link.Member.Name)).IfNone("")), state => Optional(read(state))) {
            Help = last.Bind(static held => held.Help),
            Write = facts
                .Bind(static held => held.Traverse(static fact => fact.Written).As())
                .Map<Func<TState, T, Fin<TState>>>(writers => (state, value) => writers
                    .Zip(owners)
                    .Rev()
                    .FoldM((object)value, (next, link) => link.Second.Read(state).ToFin(Fault.Of(UIReason.Missing, key)).Bind(owner => link.First(owner, next)))
                    .As()
                    .Bind(made => made is TState whole ? FinSucc(whole) : Fault.Of(UIReason.Derived, made))),
            Domain = state => ruled.Bind(rule => rule(state)).IfNone(typical),
            Default = last.Bind(static held => held.Default).Bind(static rest => rest is T held ? Some(held) : None).Map<Func<TState, T>>(static rest => _ => rest),
        };
    }

    private static Option<Seq<StateShape.Member>> Facts(Type root, Seq<MemberExpression> chain)
        => chain.FoldM((Shape: StateShape.Of(root), Members: Seq<StateShape.Member>()), static (held, link) => held.Shape switch {
            StateShape.Record { Members: var members } => members
                .Find(member => member.Key == new Key.Named(link.Member.Name))
                .Map(member => (Shape: member.Shape, Members: held.Members.Add(member))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
        }).As().Map(static held => held.Members);

    private static Option<Func<TState, Option<Domain<T>>>> Ruled<TState, T>(Seq<MemberExpression> chain, Seq<(Type Type, Func<TState, Option<object>> Read)> owners)
        where TState : notnull where T : notnull
        => toSeq(Range(0, owners.Count))
            .Choose(depth => StateShape.Ruled(owners[depth].Type).Find(Keyed(chain.Skip(depth))).Map(rule => (Owner: owners[depth].Read, Rule: rule)))
            .Head
            .Map<Func<TState, Option<Domain<T>>>>(static found => state => found.Owner(state).Bind(owner => found.Rule(owner) is Domain<T> domain ? Some(domain) : None));

    private static Domain<T> Typical<T>(StateShape.Member member) where T : notnull
        => member.Shape switch {
            StateShape.Value { Quantity: var quantity }
                => (quantity.Map(static held => s_presets.Find(preset => preset.Quantity == held).IfNone(() => new Scale(held))) || member.Range.Map(static _ => Scale.Free))
                    .Map(scale => member.Range.Map(ends => scale.Within(ends.Low, ends.High)).IfNone(scale))
                    .Map<Domain<T>>(static scale => new Domain<T>.Measured(scale))
                    .IfNone(() => new Domain<T>.Any()),
            StateShape.Choice { Items: var items } => new Domain<T>.Offered(items.Choose(static item => item.Item is T offered ? Some(offered) : None)),
            StateShape.Cases { Instances: var instances } => new Domain<T>.Offered(instances.Choose(static item => item is T offered ? Some(offered) : None)),
            StateShape.Record or StateShape.Sequence or StateShape.Optional => new Domain<T>.Any(),
        };
}
