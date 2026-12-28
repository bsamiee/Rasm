using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static readonly ConditionalWeakTable<StateShape, ConcurrentDictionary<Key, Lazy<Property<TState>>>> s_walked = [];
    internal static readonly ConditionalWeakTable<StateShape, Lazy<Seq<Property<TState>>>> s_leaves = [];

    public Seq<string> Section { get; init; }
    public Option<string> Help { get; init; }

    public abstract StateShape Shape { get; }

    public abstract bool Settable { get; }

    public abstract Seq<TState> Across(TState state, int count);

    public abstract Bound In(Snapshot<TState> state, bool primary = false);

    public abstract Option<double> Number(TState state);

    public abstract Option<Scale> Measure(TState state);

    public abstract string Said(TState state, QuantityFormat format);

    public abstract Option<Fin<TState>> Changed(TState state, Func<double, double> change);

    public abstract Option<Func<TState, Fin<TState>>> Reset { get; }

    public abstract TResult Open<TResult>(IShapeReader<TResult> reader);

    public abstract Property<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;

    public abstract Property<TOuter> Under<TOuter>(Property<TOuter, TState> owner) where TOuter : notnull;

    [Description("The same property with its scale changed, where it has one")]
    public abstract Property<TState> Scaled(Func<Scale, Scale> change);

    [Description("The same property with the value it has in another state as its default")]
    public abstract Property<TState> Defaulted(Func<TState, TState> rest);

    public abstract Seq<Difference<TState>> Differences(TState start, TState end);
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    private sealed record Inside : IShapeReader<Seq<Property<T>>> {
        public Seq<Property<T>> Read<TInner>() where TInner : notnull
            => [new Property<T, TInner>(new Key.Path([]), StateShape.Worded(typeof(TInner).Name), static value => value switch {
                Option<TInner> held => held,
                TInner held => Some(held),
                _ => None,
            }) {
                Write = Some<Func<T, TInner, Fin<T>>>(static (_, inner) => (Some(inner), inner) switch {
                    (T made, _) => made,
                    (_, T made) => made,
                    _ => Fault.Of(EditingReason.Unfit, typeof(T)),
                }),
            }];
    }

    private sealed record Items(T From, T To) : IShapeReader<Seq<Property<T>>> {
        public Seq<Property<T>> Read<TItem>() where TItem : notnull
            => (from list in StateShape.Collection<T, TItem>()
                from made in list.Made
                where list.Items(From).Count == list.Items(To).Count
                select list.Items(From).Map(Property<T> (_, index) => new Property<T, TItem>(
                    new Key.Ordinal((uint)index), "", held => list.Items(held).At(index)) {
                    Write = Some<Func<T, TItem, Fin<T>>>((held, item) => made(list.Items(held).Map((kept, at) => at == index ? item : kept).Strict())),
                }).Strict()).IfNone([]);
    }

    public Func<TState, Option<T>> Read { get; }
    public Option<Func<TState, T, Fin<TState>>> Write { get; init; }
    public Func<TState, Domain<T>> Domain { get; init; } = static _ => new Domain<T>.Any();
    public Option<Func<TState, Option<T>>> Default { get; init; }
    internal Option<StateShape> ResolvedShape { get; init; }

    public Property(Key key, string name, Func<TState, Option<T>> read) : base(key, name) => Read = read;

    public override StateShape Shape => ResolvedShape.IfNone(StateShape.Of<T>);

    public override bool Settable => Write.IsSome;

    public override Bound<T> In(Snapshot<TState> state, bool primary = false) {
        Option<TState> first = state.Targets.Head;
        Seq<Option<T>> values = state.Targets.Map(Read).Strict();
        Option<T> value = values.Head.Bind(static current => current);
        bool mixed = values.Tail.Exists(current => current != value);
        bool settable = Write.IsSome && !state.Locked.Exists(Key.Within);
        Domain<T> domain = first.Map(Domain).IfNone(static () => new Domain<T>.Any());
        Option<T> sharedDefault = state.Default.Bind(Read);
        Option<T> DefaultAt(TState target) => sharedDefault || Default.Bind(read => read(target));
        Edit<TState> Lifted(Edit<T> edit) => edit.In(Read, (target, next) => Written(target, next, state.Targets, edit.Phase));
        Fin<TState> Clamped(TState target, T next)
            => Write.ToFin(Fault.Of(EditingReason.ReadOnly, Key)).Bind(write => Domain(target).Clamped(next).Bind(held => write(target, held)));

        return new(Key, Name, mixed && !primary ? None : value, edit => {
            Edit<TState> lifted = Lifted(edit);
            return state.Edited(this, edit.Phase == EditPhase.Preview || edit.Phase == EditPhase.Begin
                ? lifted with { Border = Some(edit.In(Read, Clamped).Change) }
                : lifted);
        }) {
            Staging = settable ? state.Staging.Map<Func<Edit<T>, StagedEdit>>(stage => edit => stage(this, Lifted(edit))) : None,
            Help = Help,
            Settable = settable,
            Mixed = mixed,
            Observed = mixed ? values : [],
            Refused = state.Refused.Find(Key).Map(refusal => domain.Refused(refusal, state.Format)),
            Format = state.Format,
            Domain = domain,
            Default = sharedDefault || first.Bind(DefaultAt),
            Restored = Write.Map(_ => IO.lift(() => state.Edited(this, new Edit<TState>(EditPhase.Commit,
                target => DefaultAt(target).Match(Some: rest => Written(target, rest), None: () => target)))).Flatten()),
        };
    }

    public Fin<TState> Written(TState state, T value)
        => Written(state, value, [], EditPhase.Commit);

    public Fin<TState> Written(TState target, T value, Seq<TState> targets, EditPhase phase)
        => Write.ToFin(Fault.Of(EditingReason.ReadOnly, Key)).Bind(write => {
            Domain<T> domain = Domain(target);
            (T at, Option<Error> refusal) = domain.Nearest(value);
            return refusal.Match(
                Some: error => phase != EditPhase.Preview && phase != EditPhase.Begin && targets.Count > 1 && domain is Domain<T>.Measured
                    && targets.Exists(other => !EqualityComparer<TState>.Default.Equals(other, target) && Domain(other).Admitted(value).IsSucc)
                    ? domain.Admitted(at).Bind(held => write(target, held))
                    : error,
                None: () => write(target, at));
        });

    public override Option<Func<TState, Fin<TState>>> Reset
        => Write.Bind(_ => Default).Map<Func<TState, Fin<TState>>>(rest => state => rest(state).Match(Some: value => Written(state, value), None: () => state));

    public override string Said(TState state, QuantityFormat format)
        => Read(state).Map(value => {
            Domain<T> domain = Domain(state);
            return format.Listed([$"{Name} {domain.Written(format, value)}",
                .. domain.DetentAt(value).Map(static mark => mark.Name).Filter(static name => name.Length > 0).ToSeq()]);
        }).IfNone(Name);

    public override Option<double> Number(TState state) => Read(state).Bind(Domain<T>.Number);

    public override Option<Scale> Measure(TState state) => Domain(state).Measure;

    public override Option<Fin<TState>> Changed(TState state, Func<double, double> change)
        => from value in Read(state)
           from number in Domain<T>.Number(value)
           from made in Domain<T>.Numbered(Some(value), change(number))
           select made.Bind(held => Written(state, Domain(state).Nearest(held).At));

    public Property<TState, TOther> Mapped<TOther>(Func<T, TOther> read, Func<TOther, Fin<T>> write, Option<Func<TState, Domain<TOther>>> domain = default) where TOther : notnull
        => Projected((_, value) => Some(read(value)), (state, value) => write(value).Bind(original => Written(state, original)), domain.IfNone(static () => static _ => new Domain<TOther>.Any()));

    private Property<TState, TOther> Projected<TOther>(
        Func<TState, T, Option<TOther>> read, Func<TState, TOther, Fin<TState>> write, Func<TState, Domain<TOther>> domain) where TOther : notnull
        => new(Key, Name, state => Read(state).Bind(value => read(state, value))) {
            Section = Section,
            Help = Help,
            Write = Write.Map(_ => write),
            Domain = domain,
            Default = Default.Map<Func<TState, Option<TOther>>>(rest => state => rest(state).Bind(value => read(state, value))),
        };

    public override Property<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new(Key, Name, outer => read(outer).Bind(Read)) {
            Section = Section,
            Help = Help,
            Write = Write.Map<Func<TOuter, T, Fin<TOuter>>>(own => (outer, value) =>
                read(outer).ToFin(Fault.Of(EditingReason.Missing, Key)).Bind(state => own(state, value)).Bind(next => write(outer, next))),
            Domain = outer => read(outer).Map(Domain).IfNone(static () => new Domain<T>.Any()),
            Default = Default.Map<Func<TOuter, Option<T>>>(own => outer => read(outer).Bind(own)),
            ResolvedShape = ResolvedShape,
        };

    public override Property<TOuter, T> Under<TOuter>(Property<TOuter, TState> owner) {
        Property<TOuter, T> lifted = Under(owner.Read, (outer, state) =>
            owner.Write.ToFin(Fault.Of(EditingReason.ReadOnly, owner.Key)).Bind(write => write(outer, state)));
        bool rooted = owner.Key is Key.Path { Segments.IsEmpty: true };
        bool leads = Key is Key.Path { Segments.IsEmpty: true } || (owner.Shape is StateShape.Record { Lead: var lead } && lead.Exists(member => member.Key == Key));
        return lifted with {
            Key = Property.Keyed([owner.Key, Key]),
            Name = leads && !rooted ? owner.Name : Name,
            Section = (rooted, leads) switch {
                (true, _) => Section,
                (false, true) => owner.Section,
                (false, false) => (owner.Section.Add(owner.Name) + Section).Strict(),
            },
            Help = leads ? Help || owner.Help : Help,
            Write = owner.Write.Bind(_ => lifted.Write),
            Domain = outer => (leads ? owner.Measure(outer) : None).Map<Domain<T>>(static scale => new Domain<T>.Measured(scale)).IfNone(() => lifted.Domain(outer)),
        };
    }

    public Property<TState, T> Rescaled(Func<TState, double> factor)
        => Projected((state, value) => Domain<T>.Multiplied(value, Times(state, factor)).ToOption(),
            (state, value) => Domain<T>.Multiplied(value, 1d / Times(state, factor)).Bind(held => Write.ToFin(Fault.Of(EditingReason.ReadOnly, Key)).Bind(own => own(state, held))),
            state => Domain(state).Rescaled(Times(state, factor))) with { ResolvedShape = ResolvedShape };

    public override Property<TState, T> Scaled(Func<Scale, Scale> change)
        => this with {
            Domain = state => Domain(state) switch {
                Domain<T>.Measured measured => measured with { Scale = change(measured.Scale) },
                var other => other,
            },
        };

    public override Property<TState, T> Defaulted(Func<TState, TState> rest) => this with { Default = Some<Func<TState, Option<T>>>(state => Read(rest(state))) };

    private double Times(TState state, Func<TState, double> factor) => Domain(state).Times(factor(state)).IfNone(1d);

    public override Seq<TState> Across(TState state, int count) => Domain(state).Spread(Read(state), count).Choose(value => Written(state, value).ToOption());

    public override TResult Open<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();

    public override Seq<Difference<TState>> Differences(TState start, TState end)
        => (from first in Write.Bind(_ => Read(start))
            from last in Read(end)
            where !EqDefault<T>.Equals(first, last)
            let parts = (Shape switch {
                StateShape.Maybe { Inner: var inner } => inner.Read(new Inside()),
                StateShape.Record or StateShape.Cases when first.GetType() == last.GetType() => Property.Derived(first),
                StateShape.Record or StateShape.Cases or StateShape.Value or StateShape.Choice or StateShape.Sequence or StateShape.Mapping => [],
            }).Bind(part => part.Under(this).Differences(start, end)).Strict()
            let items = (Shape is StateShape.Sequence { Set: false, Element: var element } ? element.Read(new Items(first, last)) : [])
                .Bind(item => item.Differences(first, last)).Strict()
            select parts.IsEmpty
                ? Seq<Difference<TState>>(new ValueDifference<TState, T>(this, start, end,
                    new Travel<T>(first, last, Measure(end), items.ForAll(static item => item.Divides) ? items : [])))
                : parts).IfNone([]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Property {
    private sealed record Link<TState, TOwner>(
        Func<TState, Option<TOwner>> Read, Option<Func<TState, TOwner, Fin<TState>>> Write, StateShape Shape, Key Key, Seq<Key> Rest)
        : IMemberReader<TOwner, Property<TState>> where TState : notnull where TOwner : notnull {
        internal Seq<(Func<TState, Option<IDomains>> Owner, Key Path)> Rulings { get; init; }
        internal Option<string> Name { get; init; }
        internal Seq<string> Section { get; init; }
        internal Option<string> Help { get; init; }
        internal Option<TOwner> Default { get; init; }
        internal Option<StateMember> Measuring { get; init; }

        internal Property<TState> Property
            => Rest.Head.Match(
                Some: next => Shape.Member(next).Bind(static member => member is IMember<TOwner> owned ? Some(owned) : None)
                    .Map(member => member.Read(this))
                    .IfNone(() => Fault.Of(EditingReason.Missing, (Shape.Type, next)).Throw<Property<TState>>()),
                None: () => {
                    Lazy<Option<Seq<TOwner>>> named = new(() => Shape.Naming.Map(held =>
                        (held.Choices<TOwner>() + Default.Filter(static rest => rest is IDomains { Title.IsSome: true }).ToSeq()).Distinct().Strict()));
                    Lazy<Domain<TOwner>> fallback = new(() => Shape switch {
                        StateShape.Value { Notation: var quantity } => Measured(Measuring.Match(Some: member => member.Measured(quantity), None: () => quantity.Map(Scale.Of))),
                        StateShape.Choice { Items: var items } => new Domain<TOwner>.Offered(toSeq(items.Map(static item => item.Item).OfType<TOwner>())),
                        StateShape.Cases { Instances: var instances } => new Domain<TOwner>.Offered(toSeq(instances.OfType<TOwner>())),
                        StateShape.Maybe { Inner: StateShape.Value { Notation: var quantity } } => Measured(Measuring.Bind(member => member.Measured(quantity))),
                        StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => Measured(Measuring.Bind(static member => member.Measured(None))),
                    });
                    static Domain<TOwner> Measured(Option<Scale> scale)
                        => scale.Map<Domain<TOwner>>(static held => new Domain<TOwner>.Measured(held)).IfNone(static () => new Domain<TOwner>.Any());
                    return new Property<TState, TOwner>(Key, Name.IfNone(() => StateShape.Worded(typeof(TState).Name)), Read) {
                        Section = Section,
                        Help = Help,
                        Write = Write,
                        Domain = state => (Rulings.Choose(ruling => ruling.Owner(state).Bind(owner => owner.Ruled<TOwner>(ruling.Path))).Head
                            || named.Value.Map<Domain<TOwner>>(items => new Domain<TOwner>.Offered((items + Read(state).ToSeq()).Distinct()) { Open = true }))
                            .IfNone(() => fallback.Value),
                        Default = Default.IsSome ? Some<Func<TState, Option<TOwner>>>(_ => Default) : None,
                        ResolvedShape = Some(Shape),
                    };
                });

        Property<TState> IMemberReader<TOwner, Property<TState>>.Read<T>(StateMember<TOwner, T> member) {
            Func<TState, Option<T>> read = state => Read(state).Bind(member.Get);
            Seq<Key> rest = Rest.Tail;
            Option<Link<TState, TOwner>> led = Some(this).Filter(from => from.Shape is StateShape.Record { Lead: var lead } && lead.Exists(held => held.Key == member.Key));
            return new Link<TState, T>(
                read,
                from write in Write
                from set in (Shape is StateShape.Cases { HasPayloads: false, Typed.IsEmpty: false } cases
                    ? cases.Typed.TraverseM(shape => shape.FindMember(member.Key)
                            .Filter(static field => field.Settable)).As()
                        .Map<Func<TOwner, T, Fin<TOwner>>>(fields => (owner, value) => cases.Unmarshal(owner).Bind(held => fields.At(held.Index))
                            .ToFin(Fault.Of(EditingReason.Missing, member.Key)).Bind(held => held.Written(owner, value)))
                    : None) || member.Set
                select new Func<TState, T, Fin<TState>>((state, value) => Read(state)
                    .ToFin(Fault.Of(EditingReason.Missing, Key)).Bind(owner => set(owner, value)).Bind(owner => write(state, owner))),
                member.Shape, Key, rest) {
                Rulings = rest.IsEmpty ? Rulings : Rulings.Add((state => read(state).Bind(value => value is IDomains domains ? Some(domains) : None), Keyed(rest))),
                Name = led.Bind(static from => from.Name) || Some(member.Name),
                Section = Name.Filter(_ => led.IsNone).Map(name => Section.Add(name)).IfNone(Section),
                Help = led.Bind(static from => from.Help) || member.Help,
                Default = Default.Bind(member.Get) || member.Default,
                Measuring = led.Bind(static from => from.Measuring) || Some<StateMember>(member).Filter(static held => held.Measures) || Measuring,
            }.Property;
        }
    }

    private sealed record Case<TState> : IShapeReader<Seq<Property<TState>>> where TState : notnull {
        internal static readonly Func<Type, Seq<Property<TState>>> s_of = memoUnsafe(static (Type type) =>
            type != typeof(TState) && StateShape.Of<TState>() is StateShape.Cases && !ClosedRecord.Offers(typeof(TState), type) ? [] : StateShape.Of(type).Read(new Case<TState>()));

        public Seq<Property<TState>> Read<TCase>() where TCase : notnull
            => typeof(TCase) == typeof(TState) ? Derived<TState>() : Derived<TCase>().Map(static property => property.Under<TState>(
                static outer => outer is TCase held ? Some(held) : None,
                static (_, value) => value is TState held ? held : Fault.Of(EditingReason.Unfit, typeof(TState)))).Strict();
    }

    // --- [OPTIONS]

    extension<TState, T>(Property<TState, Option<T>> property) where TState : notnull where T : notnull {
        public Property<TState, T> Inside() {
            Property<TState, T> inside = Of<T, T>([]).Under<Option<T>>(static held => held, static (_, inner) => Some(inner)).Under(property);
            return inside with {
                Domain = state => property.Domain(state) is Domain<Option<T>>.Offered { Items: var items, Open: var open }
                    ? new Domain<T>.Offered(items.Somes()) { Open = open } : inside.Domain(state),
            };
        }
    }

    extension<TState, T>(Property<TState, Alternatives<T>> property) where TState : notnull where T : notnull {
        [Description("The chosen case as a setting, where each case returns with what it was set to")]
        public Property<TState, T> Chosen
            => new Property<Alternatives<T>, T>(new Key.Path([]), "", static held => Some(held.Value)) {
                Write = Some<Func<Alternatives<T>, T, Fin<Alternatives<T>>>>(static (held, value) => held.With(value)),
                Domain = static _ => StateShape.Of<T>() is StateShape.Cases { Instances: var seeds } ? new Domain<T>.Offered(toSeq(seeds.OfType<T>())) : new Domain<T>.Any(),
            }.Under(property) with { Default = property.Default.Map<Func<TState, Option<T>>>(static rest => state => rest(state).Map(static held => held.Value)) };
    }

    // --- [MEMBERS]

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull
        => Of<TState, T>(StateShape.Of<TState>(), Chain(member.Body));

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>> write) where TState : notnull where T : notnull
        => Of(member) with { Write = write };

    public static Property<TState, T> Of<TState, T>(params Seq<Key> path) where TState : notnull where T : notnull
        => Of<TState, T>(StateShape.Of<TState>(), path);

    public static Property<TState, T> Of<TState, T>(StateShape shape, params Seq<Key> path) where TState : notnull where T : notnull
        => Walked<TState>(shape, path) switch {
            Property<TState, T> typed => typed,
            var other => Fault.Of(EditingReason.Unfit, (other.Key, other.GetType())).Throw<Property<TState, T>>(),
        };

    public static Property<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull {
        Property<TState, Option<TInner>> held = Of(outer);
        Property<TState, T> lifted = Of(member).Under<TState>(
            state => held.Read(state).Bind(static inner => inner),
            (state, next) => held.Written(state, Some(next)));
        return lifted with { Key = lifted.Key.Under(held.Key), Write = held.Write.Bind(_ => lifted.Write) };
    }

    public static Seq<Property<TState>> Derived<TState>() where TState : notnull => Derived<TState>(StateShape.Of<TState>());

    public static Seq<Property<TState>> Derived<TState>(StateShape shape) where TState : notnull
        => Property<TState>.s_leaves.GetValue(shape, static root => new Lazy<Seq<Property<TState>>>(
            () => Leaves<TState>(root, root, [], []).Strict(), LazyThreadSafetyMode.PublicationOnly)).Value;

    public static Seq<Property<TState>> Derived<TState>(TState state) where TState : notnull => Case<TState>.s_of(state.GetType());

    private static Property<TState> Walked<TState>(StateShape shape, Seq<Key> path) where TState : notnull {
        Key key = Keyed(path);
        return Property<TState>.s_walked.GetValue(shape, static _ => new ConcurrentDictionary<Key, Lazy<Property<TState>>>())
            .GetOrAdd(key, static (named, root) => new Lazy<Property<TState>>(() => {
                Seq<Key> segments = named is Key.Path { Segments: var flattened } ? flattened : Seq(named);
                return new Link<TState, TState>(static held => Some(held), Some<Func<TState, TState, Fin<TState>>>(static (_, next) => next), root, named, segments) {
                    Rulings = segments.IsEmpty ? [] : [(static held => held is IDomains domains ? Some(domains) : None, named)],
                }.Property;
            }, LazyThreadSafetyMode.PublicationOnly), shape).Value;
    }

    private static Seq<Property<TState>> Leaves<TState>(StateShape root, StateShape shape, Seq<Key> path, LanguageExt.HashSet<Type> opened) where TState : notnull {
        LanguageExt.HashSet<Type> next = opened.TryAdd(shape.Type);
        return shape switch {
            StateShape.Record { Members: var members } => members.Bind(member => member.Shape switch {
                StateShape.Record when !next.Contains(member.Shape.Type) => Leaves<TState>(root, member.Shape, path.Add(member.Key), next),
                StateShape.Record or StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                    or StateShape.Maybe => [Walked<TState>(root, path.Add(member.Key))],
            }),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };
    }

    // --- [CHAINS]

    private static Seq<Key> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner, Member: var member } => Chain(owner)
                .Add(new Key.Named(member.GetCustomAttribute<PropertyShapeAttribute>(inherit: false)?.Name ?? member.Name)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            ParameterExpression => [],
            _ => Fault.Of(EditingReason.Unreadable, body).Throw<Seq<Key>>(),
        };

    public static Key Keyed(LambdaExpression member) => Keyed(Chain(member.Body));

    public static Key Keyed(Seq<Key> path) {
        Key.Path flattened = new(path);
        return flattened.Segments is [var only] ? only : flattened;
    }
}
