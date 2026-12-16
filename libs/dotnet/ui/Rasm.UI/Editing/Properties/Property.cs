using System.Collections.Concurrent;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static Seq<Property<TState>> Leaves { get; } = Property.Leaves<TState>(StateShape.Of<TState>(), [], []);

    public Option<string> Help { get; init; }

    public abstract Seq<TState> Across(TState state, int count);

    public abstract TResult Open<TResult>(IShapeReader<TResult> reader);
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    internal static readonly ConcurrentDictionary<Key, Lazy<Property<TState, T>>> s_kept = new();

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
        => Write.ToSeq().Bind(write => Domain(state).Spread(Read(state), count).Choose(value => write(state, value).ToOption()));

    public override TResult Open<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();
}

public abstract record Bound(Key Key, string Name) {
    public Option<string> Help { get; init; }
    public bool Settable { get; init; }
    public bool Mixed { get; init; }
    public Option<Error> Refused { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);

    public abstract bool Changed { get; }

    public abstract Option<string> Text { get; }

    public abstract IO<Unit> Reset { get; }

    public abstract IO<Unit> Stepped(int steps, Gear gear);

    public abstract TResult Read<TResult>(IShapeReader<TResult> reader);
}

public sealed record Bound<T>(Key Key, string Name, Option<T> Value, Func<Edit<T>, IO<Unit>> Edited) : Bound(Key, Name) where T : notnull {
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<T> Default { get; init; }

    public override bool Changed => Default.Exists(rest => Some(rest) != Value);

    public override Option<string> Text => Value.Map(value => Domain.Written(Format, value));

    public override IO<Unit> Reset => Default.Map(rest => Write(EditPhase.Commit, rest)).IfNone(unitIO);

    public override IO<Unit> Stepped(int steps, Gear gear)
        => Value.Bind(value => Domain.Nudged(value, steps, gear)).Map(moved => IO.lift(moved).Bind(next => Write(EditPhase.Step, next))).IfNone(unitIO);

    public IO<Unit> Write(EditPhase phase, T value) => Edited(Edit.To(phase, value));

    public override TResult Read<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();

    public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] Bound<T>? other)
        => other is not null && base.Equals(other) && Value == other.Value && Default == other.Default && Domain == other.Domain;

    public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Value, Default, Domain);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Property {
    private static readonly Seq<Scale> s_presets = [Scale.Free, Scale.Count, Scale.Percent, Scale.Length, Scale.Angle];

    // --- [MEMBERS]

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull {
        Seq<MemberExpression> chain = Chain(member.Body);
        Key key = Keyed(chain);
        return Property<TState, T>.s_kept.GetOrAdd(key, static (held, made) => new Lazy<Property<TState, T>>(() => Made(made.Member, made.Chain, held)), (Member: member, Chain: chain)).Value;
    }

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>> write) where TState : notnull where T : notnull
        => Of(member) with { Write = write };

    public static Property<TState, T> Of<TState, T>(params Seq<MemberInfo> chain) where TState : notnull where T : notnull {
        ParameterExpression state = Expression.Parameter(typeof(TState));
        return Of(Expression.Lambda<Func<TState, T>>(chain.Fold(state, static Expression (owner, member) => Expression.MakeMemberAccess(owner, member)), state));
    }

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

    internal static Seq<Property<TState>> Leaves<TState>(StateShape shape, Seq<MemberInfo> chain, HashSet<Type> opened) where TState : notnull
        => shape switch {
            StateShape.Record { Members: var members } when !opened.Contains(shape.Type) => members.Bind(member => member.Info.ToSeq().Bind(info => member.Shape switch {
                StateShape.Record => Leaves<TState>(member.Shape, chain.Add(info), opened.TryAdd(shape.Type)),
                StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [member.Shape.Read(new Leaf<TState>(chain.Add(info)))],
            })),
            StateShape.Record or StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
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

    private static Seq<(Type Type, Func<TState, Option<object>> Read)> Owners<TState>(ParameterExpression state, Seq<MemberExpression> chain) where TState : notnull
        => Seq<(Type Type, Func<TState, Option<object>> Read)>((typeof(TState), static owner => Some<object>(owner)))
            + chain.Init
                .Map(link => (link.Type, Read: Expression.Lambda<Func<TState, object?>>(Expression.Convert(link, typeof(object)), state).Compile()))
                .Map<(Type Type, Func<TState, Option<object>> Read)>(static held => (held.Type, owner => Optional(held.Read(owner))));

    private sealed record Leaf<TState>(Seq<MemberInfo> Chain) : IShapeReader<Property<TState>> where TState : notnull {
        public Property<TState> Read<T>() where T : notnull => Of<TState, T>(Chain);
    }

    // --- [FACTS]

    private static Property<TState, T> Made<TState, T>(Expression<Func<TState, T>> member, Seq<MemberExpression> chain, Key key) where TState : notnull where T : notnull {
        Func<TState, T> read = member.Compile();
        Seq<(Type Type, Func<TState, Option<object>> Read)> owners = Owners<TState>(member.Parameters[0], chain);
        Option<(StateShape Shape, Seq<StateMember> Members)> facts = Facts(typeof(TState), chain);
        Option<StateMember> last = facts.Bind(static held => held.Members.Last);
        Option<Func<TState, Option<Domain<T>>>> ruled = Ruled<TState, T>(chain, owners);
        Domain<T> typical = facts.Map(held => Typical<T>(held.Shape, last.Bind(static member => member.Range))).IfNone(() => new Domain<T>.Any());
        return new(key, last.Map(static held => held.Name).IfNone(() => chain.Last.Map(static link => StateShape.Worded(link.Member.Name)).IfNone(static () => StateShape.Worded(typeof(TState).Name))), state => Optional(read(state))) {
            Help = last.Bind(static held => held.Help),
            Write = facts
                .Bind(static held => held.Members.Traverse(static fact => fact.Written).As())
                .Map<Func<TState, T, Fin<TState>>>(writers => (state, value) => writers
                    .Zip(owners)
                    .Rev()
                    .FoldM((object)value, (next, link) => link.Second.Read(state).ToFin(Fault.Of(UIReason.Missing, key)).Bind(owner => link.First(owner, next)))
                    .As()
                    .Bind(made => made is TState whole ? Fin.Succ(whole) : Fault.Of(UIReason.Derived, made))),
            Domain = state => ruled.Bind(rule => rule(state)).IfNone(typical),
            Default = last.Bind(static held => held.Default).Bind(static rest => rest is T held ? Some(held) : None).Map<Func<TState, T>>(static rest => _ => rest),
        };
    }

    private static Option<(StateShape Shape, Seq<StateMember> Members)> Facts(Type root, Seq<MemberExpression> chain)
        => chain.FoldM((Shape: StateShape.Of(root), Members: Seq<StateMember>()), static (held, link) => (held.Shape switch {
            StateShape.Record { Members: var members } => members,
            StateShape.Value { Members: var members } => members,
            StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
        })
            .Find(member => member.Key == new Key.Named(link.Member.Name))
            .Map(member => (member.Shape, Members: held.Members.Add(member)))).As();

    private static Option<Func<TState, Option<Domain<T>>>> Ruled<TState, T>(Seq<MemberExpression> chain, Seq<(Type Type, Func<TState, Option<object>> Read)> owners)
        where TState : notnull where T : notnull
        => toSeq(Range(0, owners.Count))
            .Choose(depth => StateShape.Ruled(owners[depth].Type).Find(Keyed(chain.Skip(depth))).Map(rule => (Owner: owners[depth].Read, Rule: rule)))
            .Head
            .Map<Func<TState, Option<Domain<T>>>>(static found => state => found.Owner(state).Bind(owner => found.Rule(owner) is Domain<T> domain ? Some(domain) : None));

    private static Domain<T> Typical<T>(StateShape shape, Option<(double Low, double High)> range) where T : notnull
        => shape switch {
            StateShape.Value { Dimension: var quantity }
                => (quantity.Map(static held => s_presets.Find(preset => preset.Dimension == held).IfNone(() => new Scale(held))) || range.Map(static _ => Scale.Free))
                    .Map(scale => range.Map(ends => scale.Within(ends.Low, ends.High)).IfNone(scale))
                    .Map<Domain<T>>(static scale => new Domain<T>.Measured(scale))
                    .IfNone(() => new Domain<T>.Any()),
            StateShape.Choice { Items: var items } => new Domain<T>.Offered(items.Choose(static item => item.Item is T offered ? Some(offered) : None)),
            StateShape.Cases { Instances: var instances } => new Domain<T>.Offered(instances.Choose(static item => item is T offered ? Some(offered) : None)),
            StateShape.Record or StateShape.Sequence or StateShape.Maybe => new Domain<T>.Any(),
        };
}
