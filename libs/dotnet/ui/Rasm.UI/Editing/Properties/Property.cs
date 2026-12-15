using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static Seq<Property<TState>> Leaves { get; } = Property.Leaves<TState>(Expression.Parameter(typeof(TState)));

    public Option<string> Help { get; init; }

    public abstract Seq<TState> Across(TState state, int count);
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    private static readonly AtomHashMap<Key, Property<TState, T>> s_kept = AtomHashMap<Key, Property<TState, T>>();

    internal Property(Key key, string name, Func<TState, Option<T>> read) : base(key, name) => Read = read;

    public Func<TState, Option<T>> Read { get; }
    public Option<Func<TState, T, Fin<TState>>> Write { get; init; }
    public Func<TState, Domain<T>> Domain { get; init; } = static _ => new Domain<T>.Any();
    public Option<Func<TState, T>> Default { get; init; }

    internal static Property<TState, T> Kept(Key key, Func<Property<TState, T>> made) => s_kept.FindOrAdd(key, made);

    public Bound<T> In(Snapshot<TState> state) {
        Seq<Option<T>> held = state.Targets.Map(Read).Distinct().Strict();
        return new(
            Key, Name,
            held.Count switch {
                1 => held.Head.Bind(static value => value),
                _ => None,
            },
            edit => Write.Match(
                Some: write => state.Edited(this, edit.In(Read, write)),
                None: () => IO.fail<Unit>(Fault.Of(UIReason.Derived, Key)))) {
            Help = Help,
            Settable = Write.IsSome,
            Mixed = held.Count > 1,
            Refused = state.Refused.Find(Key),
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

    // --- [MEMBERS]

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull
        => Property<TState, T>.Kept(Keyed(member), () => Made(member));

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

    internal static Seq<Property<TState>> Leaves<TState>(ParameterExpression state) where TState : notnull => Members<TState>(StateShape.Of<TState>(), state, state);

    // --- [CHAINS]

    private static Seq<MemberInfo> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner, Member: var member } => Chain(owner).Add(member),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            ParameterExpression => [],
            _ => Fault.Of(UIReason.Derived, body).Throw<Seq<MemberInfo>>(),
        };

    private static Key Keyed(Seq<MemberInfo> chain) => Keyed(chain.Map<Key>(static link => new Key.Named(link.Name)));

    private static Key Keyed(Seq<Key> names) => names.Head.Filter(_ => names.Tail.IsEmpty).IfNone(() => new Key.Path(names));

    private static Option<Seq<StateShape.Member>> Facts(Type root, Seq<MemberInfo> chain)
        => chain.FoldM((Shape: StateShape.Of(root), Members: Seq<StateShape.Member>()), static (held, link) => held.Shape switch {
            StateShape.Record { Members: var members } => members.Find(member => member.Key == new Key.Named(link.Name)).Map(member => (member.Shape, held.Members.Add(member))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
        }).As().Map(static held => held.Members);

    private static Seq<Property<TState>> Members<TState>(StateShape shape, ParameterExpression state, Expression held) where TState : notnull
        => shape switch {
            StateShape.Record { Members: var members }
                => members.Bind(member => member.Info.ToSeq().Bind(info => Leaf<TState>(member.Shape, state, Expression.MakeMemberAccess(held, info)))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => [],
        };

    private static Seq<Property<TState>> Leaf<TState>(StateShape shape, ParameterExpression state, Expression held) where TState : notnull
        => shape switch {
            StateShape.Record => Members<TState>(shape, state, held),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional
                => (s_of.MakeGenericMethod(typeof(TState), shape.Type).Invoke(null, [Expression.Lambda(typeof(Func<,>).MakeGenericType(typeof(TState), shape.Type), held, state)])
                    is Property<TState> property ? Some(property) : None).ToSeq(),
        };

    // --- [FACTS]

    private static Property<TState, T> Made<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull {
        Func<TState, T> read = member.Compile();
        Seq<MemberInfo> chain = Chain(member.Body);
        Option<Seq<StateShape.Member>> facts = Facts(typeof(TState), chain);
        Option<StateShape.Member> last = facts.Bind(static held => held.Last);
        Domain<T> typical = last.Map(Typical<T>).IfNone(() => new Domain<T>.Any());
        Option<Func<TState, Option<Domain<T>>>> ruled = Ruled<TState, T>(chain);
        return new(
            Keyed(chain),
            last.Map(static held => held.Name).IfNone(() => chain.Last.Map(static link => StateShape.Worded(link.Name)).IfNone("")),
            state => Optional(read(state))) {
            Help = last.Bind(static held => held.Help),
            Write = facts
                .Bind(static held => held.Traverse(static fact => fact.Info.Bind(info => fact.Written.Map(written => (Read: StateShape.Held(info), Written: written)))).As())
                .Map<Func<TState, T, Fin<TState>>>(static links => (state, value) =>
                    Rebuilt(links, state, value).Bind(static next => next is TState made ? FinSucc(made) : Fault.Of(UIReason.Derived, next))),
            Domain = state => ruled.Bind(rule => rule(state)).IfNone(typical),
            Default = last.Bind(static held => held.Default).Bind(static rest => rest is T held ? Some(held) : None).Map<Func<TState, T>>(static rest => _ => rest),
        };
    }

    private static Fin<object> Rebuilt(Seq<(Func<object, object?> Read, Func<object, object, Fin<object>> Written)> links, object owner, object value)
        => links.Head
            .Map(head => links.Tail.IsEmpty
                ? head.Written(owner, value)
                : Optional(head.Read(owner)).ToFin(Fault.Of(UIReason.Missing, owner)).Bind(inner => Rebuilt(links.Tail, inner, value)).Bind(next => head.Written(owner, next)))
            .IfNone(() => FinSucc(value));

    private static Option<Func<TState, Option<Domain<T>>>> Ruled<TState, T>(Seq<MemberInfo> chain) where TState : notnull where T : notnull
        => toSeq(Enumerable.Range(0, chain.Count))
            .Choose(at => StateShape.Ruled(at switch { 0 => typeof(TState), _ => StateShape.Typed(chain[at - 1]) }).Find(Keyed(chain.Skip(at)))
                .Map(rule => (Readers: chain.Take(at).Map(StateShape.Held).Strict(), Rule: rule)))
            .Head
            .Map<Func<TState, Option<Domain<T>>>>(static found => state => found.Readers
                .Fold(Some<object>(state), static (held, read) => held.Bind(owner => Optional(read(owner))))
                .Bind(owner => found.Rule(owner) is Domain<T> domain ? Some(domain) : None));

    private static Domain<T> Typical<T>(StateShape.Member member) where T : notnull
        => member.Shape switch {
            StateShape.Value { Quantity: var quantity }
                => (quantity.Map(static held => Seq(Scale.Count).Find(preset => preset.Quantity == held).IfNone(() => new Scale(held))) || member.Range.Map(static _ => Scale.Free))
                .Map(scale => member.Range.Map(ends => scale.Within(ends.Low, ends.High)).IfNone(scale))
                .Map<Domain<T>>(static scale => new Domain<T>.Measured(scale))
                .IfNone(() => new Domain<T>.Any()),
            StateShape.Choice { Items: var items } => new Domain<T>.Offered(items.Choose(static item => item.Item is T offered ? Some(offered) : None)),
            StateShape.Cases { Instances: var instances } => new Domain<T>.Offered(instances.Choose(static item => item is T offered ? Some(offered) : None)),
            StateShape.Record or StateShape.Sequence or StateShape.Optional => new Domain<T>.Any(),
        };
}
