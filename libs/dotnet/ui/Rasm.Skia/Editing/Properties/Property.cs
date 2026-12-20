using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static readonly ConditionalWeakTable<StateShape, ConcurrentDictionary<Key, Lazy<Property<TState>>>> s_walked = [];
    internal static readonly ConditionalWeakTable<StateShape, Lazy<Seq<Property<TState>>>> s_leaves = [];

    public Option<string> Help { get; init; }

    public abstract Seq<TState> Across(TState state, int count);

    public abstract Bound In(Snapshot<TState> state, bool primary = false);

    internal abstract StateShape Shape { get; }

    public abstract Option<double> Number(TState state);

    public abstract Option<Scale> Measure(TState state);

    public abstract string Said(TState state, QuantityFormat format);

    public abstract Option<Fin<TState>> Changed(TState state, Func<double, double> change);

    public abstract TResult Open<TResult>(IShapeReader<TResult> reader);

    public abstract Property<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    public Property(Key key, string name, Func<TState, Option<T>> read) : base(key, name) => Read = read;

    public Func<TState, Option<T>> Read { get; }
    public Option<Func<TState, T, Fin<TState>>> Write { get; init; }
    public Func<TState, Domain<T>> Domain { get; init; } = static _ => new Domain<T>.Any();
    public Option<Func<TState, Option<T>>> Default { get; init; }
    internal Option<StateShape> ResolvedShape { get; init; }

    internal override StateShape Shape => ResolvedShape.IfNone(StateShape.Of<T>);

    public override Bound<T> In(Snapshot<TState> state, bool primary = false) {
        Option<TState> first = state.Targets.Head;
        Seq<Option<T>> values = state.Targets.Map(Read).Strict();
        Option<T> value = values.Head.Bind(static current => current);
        bool mixed = values.Tail.Exists(current => current != value);
        bool settable = Write.IsSome && !state.Locked.Exists(Key.Within);
        Option<T> sharedDefault = state.Default.Bind(Read);
        Option<T> DefaultAt(TState target) => sharedDefault || Default.Bind(read => read(target));
        Edit<TState> Lifted(Edit<T> edit) => edit.In(Read, (target, next) => Written(target, next, state.Targets, edit.Phase));
        Fin<TState> Clamped(TState target, T next) {
            Domain<T> domain = Domain(target);
            return Write.ToFin(Fault.Of(SkiaReason.Derived, Key)).Bind(write => domain.Admitted(domain.Nearest(next).At).Bind(held => write(target, held)));
        }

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
            Refused = state.Refused.Find(Key),
            Format = state.Format,
            Domain = first.Map(Domain).IfNone(static () => new Domain<T>.Any()),
            Default = sharedDefault || first.Bind(DefaultAt),
            Restored = Write.Map(_ => IO.lift(() => state.Edited(this, new Edit<TState>(EditPhase.Commit,
                target => DefaultAt(target).Match(Some: rest => Written(target, rest), None: () => target)))).Flatten()),
        };
    }

    public Fin<TState> Written(TState state, T value)
        => Written(state, value, [], EditPhase.Commit);

    public Fin<TState> Written(TState target, T value, Seq<TState> targets, EditPhase phase)
        => Write.ToFin(Fault.Of(SkiaReason.Derived, Key)).Bind(write => {
            Domain<T> domain = Domain(target);
            (T at, Option<Error> refusal) = domain.Nearest(value);
            return refusal.Match(
                Some: error => phase != EditPhase.Preview && phase != EditPhase.Begin && targets.Count > 1 && domain is Domain<T>.Measured
                    && targets.Exists(other => !EqualityComparer<TState>.Default.Equals(other, target) && Domain(other).Admitted(value).IsSucc)
                    ? domain.Admitted(at).Bind(held => write(target, held))
                    : error,
                None: () => write(target, at));
        });

    public override string Said(TState state, QuantityFormat format)
        => Read(state).Map(value => {
            Domain<T> domain = Domain(state);
            return format.Culture.TextInfo.Listed([$"{Name} {domain.Written(format, value)}",
                .. domain.LandmarkAt(value).Map(static mark => mark.Name).Filter(static name => name.Length > 0).ToSeq()]);
        }).IfNone(Name);

    public override Option<double> Number(TState state) => Read(state).Bind(Domain<T>.Number);

    public override Option<Scale> Measure(TState state) => Domain(state).Measure;

    public override Option<Fin<TState>> Changed(TState state, Func<double, double> change)
        => from value in Read(state)
           from number in Domain<T>.Number(value)
           from made in Domain<T>.Numbered(Some(value), change(number))
           select made.Bind(held => Written(state, Domain(state).Nearest(held).At));

    public Property<TState, TOther> Mapped<TOther>(Func<T, TOther> read, Func<TOther, Fin<T>> write, Option<Func<TState, Domain<TOther>>> domain = default) where TOther : notnull
        => new(Key, Name, state => Read(state).Map(read)) {
            Help = Help,
            Write = Write.Map<Func<TState, TOther, Fin<TState>>>(_ => (state, value) => write(value).Bind(original => Written(state, original))),
            Domain = domain.IfNone(static () => static _ => new Domain<TOther>.Any()),
            Default = Default.Map<Func<TState, Option<TOther>>>(rest => state => rest(state).Map(read)),
        };

    public override Property<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new(Key, Name, outer => read(outer).Bind(Read)) {
            Help = Help,
            Write = Write.Map<Func<TOuter, T, Fin<TOuter>>>(own => (outer, value) =>
                read(outer).ToFin(Fault.Of(SkiaReason.Missing, Key)).Bind(state => own(state, value)).Bind(next => write(outer, next))),
            Domain = outer => read(outer).Map(Domain).IfNone(static () => new Domain<T>.Any()),
            Default = Default.Map<Func<TOuter, Option<T>>>(own => outer => read(outer).Bind(own)),
            ResolvedShape = ResolvedShape,
        };

    public Property<TState, T> Rescaled(Func<TState, double> factor)
        => new(Key, Name, state => Read(state).Bind(value => Domain<T>.Multiplied(value, Times(state, factor)).ToOption())) {
            Help = Help,
            Write = Write.Map<Func<TState, T, Fin<TState>>>(own => (state, value) => Domain<T>.Multiplied(value, 1d / Times(state, factor)).Bind(held => own(state, held))),
            Domain = state => Domain(state).Rescaled(Times(state, factor)),
            Default = Default.Map<Func<TState, Option<T>>>(own => state => own(state).Bind(rest => Domain<T>.Multiplied(rest, Times(state, factor)).ToOption())),
            ResolvedShape = ResolvedShape,
        };

    private double Times(TState state, Func<TState, double> factor) => Domain(state).Times(factor(state)).IfNone(1d);

    public override Seq<TState> Across(TState state, int count) => Domain(state).Spread(Read(state), count).Choose(value => Written(state, value).ToOption());

    public override TResult Open<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Property {
    private static readonly Seq<Scale> s_presets = [Scale.Free, Scale.Count, Scale.Percent, Scale.Length, Scale.Angle];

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
            var other => Fault.Of(SkiaReason.Derived, (other.Key, other.GetType())).Throw<Property<TState, T>>(),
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

    internal static Key Keyed(LambdaExpression member) => Keyed(Chain(member.Body));

    private static Seq<Property<TState>> Leaves<TState>(StateShape root, StateShape shape, Seq<Key> path, LanguageExt.HashSet<Type> opened) where TState : notnull
        => shape switch {
            StateShape.Record { Members: var members } when !opened.Contains(shape.Type) => members.Bind(member => member.Shape switch {
                StateShape.Record => Leaves<TState>(root, member.Shape, path.Add(member.Key), opened.TryAdd(shape.Type)),
                StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                    or StateShape.Maybe => [Walked<TState>(root, path.Add(member.Key))],
            }),
            StateShape.Record or StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    // --- [CHAINS]

    private static Seq<Key> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner, Member: var member } => Chain(owner)
                .Add(new Key.Named(member.GetCustomAttribute<PropertyShapeAttribute>(inherit: false)?.Name ?? member.Name)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            ParameterExpression => [],
            _ => Fault.Of(SkiaReason.Derived, body).Throw<Seq<Key>>(),
        };

    internal static Key Keyed(Seq<Key> path) {
        Key.Path flattened = new(path);
        return flattened.Segments is [var only] ? only : flattened;
    }

    // --- [LINKS]

    private sealed record Link<TState, TOwner>(
        Func<TState, Option<TOwner>> Read, Option<Func<TState, TOwner, Fin<TState>>> Write, StateShape Shape, Key Key, Seq<Key> Rest)
        : IMemberReader<TOwner, Property<TState>> where TState : notnull where TOwner : notnull {
        internal Seq<(Func<TState, Option<IDomains>> Owner, Key Path)> Rulings { get; init; }
        internal Option<string> Name { get; init; }
        internal Option<string> Help { get; init; }
        internal Option<TOwner> Default { get; init; }
        internal Option<(double Low, double High)> Range { get; init; }

        internal Property<TState> Property
            => Rest.Head.Match(
                Some: next => Shape.Member(next).Bind(static member => member is StateMember<TOwner> owned ? Some(owned) : None)
                    .Map(member => member.Read(this))
                    .IfNone(() => Fault.Of(SkiaReason.Derived, (Shape.Type, next)).Throw<Property<TState>>()),
                None: () => {
                    Lazy<Domain<TOwner>> fallback = new(() => Shape switch {
                        StateShape.Value { Notation: var quantity }
                            => (quantity.Map(static held => s_presets.Find(preset => preset.Notation == held).IfNone(() => new Scale(held))) || Range.Map(static _ => Scale.Free))
                                .Map(scale => Range.Map(ends => scale.Within(ends.Low, ends.High)).IfNone(scale))
                                .Map<Domain<TOwner>>(static scale => new Domain<TOwner>.Measured(scale))
                                .IfNone(static () => new Domain<TOwner>.Any()),
                        StateShape.Choice { Items: var items } => new Domain<TOwner>.Offered(toSeq(items.Map(static item => item.Item).OfType<TOwner>())),
                        StateShape.Cases { Instances: var instances } => new Domain<TOwner>.Offered(toSeq(instances.OfType<TOwner>())),
                        StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new Domain<TOwner>.Any(),
                    });
                    return new Property<TState, TOwner>(Key, Name.IfNone(() => StateShape.Worded(typeof(TState).Name)), Read) {
                        Help = Help,
                        Write = Write,
                        Domain = state => Rulings.Choose(ruling => ruling.Owner(state).Bind(owner => owner.Ruled<TOwner>(ruling.Path))).Head.IfNone(() => fallback.Value),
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
                from set in member.Set || (Shape is StateShape.Cases { HasPayloads: false, Variants.IsEmpty: false } cases
                    ? cases.Variants.TraverseM(variant => variant.Shape.FindMember(member.Key)
                            .Filter(static field => field.Settable)).As()
                        .Map<Func<TOwner, T, Fin<TOwner>>>(fields => (owner, value) => cases.Unmarshal(owner).Bind(held => fields.At(held.Index))
                            .ToFin(Fault.Of(SkiaReason.Missing, member.Key)).Bind(held => held.Written(owner, value)))
                    : None)
                select new Func<TState, T, Fin<TState>>((state, value) => Read(state)
                    .ToFin(Fault.Of(SkiaReason.Missing, Key)).Bind(owner => set(owner, value)).Bind(owner => write(state, owner))),
                member.Shape, Key, rest) {
                Rulings = rest.IsEmpty ? Rulings : Rulings.Add((state => read(state).Bind(value => value is IDomains domains ? Some(domains) : None), Keyed(rest))),
                Name = led.Bind(static from => from.Name) || Some(member.Name),
                Help = led.Bind(static from => from.Help) || member.Help,
                Default = Default.Bind(member.Get) || member.Default,
                Range = led.Bind(static from => from.Range) || member.Range,
            }.Property;
        }
    }
}
