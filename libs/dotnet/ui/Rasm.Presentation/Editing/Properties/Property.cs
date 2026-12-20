using System.Collections.Concurrent;
using System.Globalization;
using System.Linq.Expressions;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Styling;

namespace Rasm.Presentation.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Property<TState>(Key Key, string Name) where TState : notnull {
    internal static Seq<Property<TState>> Leaves { get; } = Property.Leaves<TState>(StateShape.Of<TState>(), [], []);

    public Option<string> Help { get; init; }

    public abstract Seq<TState> Across(TState state, int count);

    public abstract string Said(TState state, QuantityFormat format);

    public abstract Option<Fin<TState>> Changed(TState state, Func<double, double> change);

    public abstract TResult Open<TResult>(IShapeReader<TResult> reader);
}

public sealed record Property<TState, T> : Property<TState> where TState : notnull where T : notnull {
    internal static readonly ConcurrentDictionary<Key, Lazy<Property<TState, T>>> s_kept = new();

    public Property(Key key, string name, Func<TState, Option<T>> read) : base(key, name) => Read = read;

    public Func<TState, Option<T>> Read { get; }
    public Option<Func<TState, T, Fin<TState>>> Write { get; init; }
    public Func<TState, Domain<T>> Domain { get; init; } = static _ => new Domain<T>.Any();
    public Option<Func<TState, Option<T>>> Default { get; init; }

    public Bound<T> In(Snapshot<TState> state) {
        Option<TState> first = state.Targets.Head;
        Seq<Option<T>> values = state.Targets.Map(Read);
        Option<T> value = values.Head.Bind(static current => current);
        bool mixed = values.Tail.Exists(current => current != value);
        Seq<T> samples = mixed ? values.Choose(static current => current) : [];
        Option<T> sharedDefault = state.Default.Bind(Read);
        Option<T> DefaultAt(TState target) => sharedDefault || Default.Bind(read => read(target));
        return new(Key, Name, mixed ? None : value, edit => {
            Edit<TState> lifted = edit.In(Read, (target, next) => Written(target, next, state.Targets, edit.Phase));
            return state.Edited(this, edit.Phase == EditPhase.Preview || edit.Phase == EditPhase.Begin
                ? lifted with {
                    Border = Some(edit.In(Read, (target, next) => {
                        Domain<T> domain = Domain(target);
                        return Applied(target, domain, domain.Nearest(next).At);
                    }).Change),
                }
                : lifted);
        }) {
            Help = Help,
            Settable = Write.IsSome && !state.Locked.Exists(Key.Within),
            Mixed = mixed,
            Reference = mixed ? value || samples.Head : None,
            Samples = samples,
            Refused = state.Refused.Find(Key),
            Format = state.Format,
            Domain = first.Map(Domain).IfNone(() => new Domain<T>.Any()),
            Default = sharedDefault || first.Bind(DefaultAt),
            Restored = Write.Map(_ => state.Edited(this, new Edit<TState>(EditPhase.Commit,
                target => DefaultAt(target).Match(Some: rest => Written(target, rest), None: () => target)))),
        };
    }

    public Fin<TState> Written(TState state, T value) => Applied(state, Domain(state), value);

    private Fin<TState> Applied(TState state, Domain<T> domain, T value)
        => from write in Write.ToFin(Fault.Of(PresentationReason.Derived, Key))
           from held in domain.Admitted(value)
           from next in write(state, held)
           select next;

    public Fin<TState> Written(TState target, T value, Seq<TState> targets, EditPhase phase) {
        Domain<T> domain = Domain(target);
        return phase != EditPhase.Preview && phase != EditPhase.Begin && targets.Count > 1 && domain is Domain<T>.Measured
            && domain.Nearest(value) is { Refusal.IsSome: true } stop && targets.Exists(other => Domain(other).Admitted(value).IsSucc)
            ? Applied(target, domain, stop.At)
            : Applied(target, domain, value);
    }

    public override string Said(TState state, QuantityFormat format)
        => Read(state).Map(value => {
            Domain<T> domain = Domain(state);
            return string.Join(", ", Seq($"{Name} {domain.Written(format, value)}") + domain.LandmarkAt(value)
                .Map(static mark => mark.Name).Filter(static name => name.Length > 0).ToSeq());
        }).IfNone(Name);

    public override Option<Fin<TState>> Changed(TState state, Func<double, double> change)
        => from value in Read(state)
           from number in Domain<T>.Number(value)
           from made in Domain<T>.Numbered(Some(value), change(number))
           select made.Bind(held => Written(state, Domain(state).Nearest(held).At));

    public Property<TState, TOther> Mapped<TOther>(Func<T, TOther> read, Func<TOther, Fin<T>> write) where TOther : notnull
        => new(Key, Name, state => Read(state).Map(read)) {
            Help = Help,
            Write = Write.Map<Func<TState, TOther, Fin<TState>>>(_ => (state, value) => write(value).Bind(original => Written(state, original))),
            Default = Default.Map<Func<TState, Option<TOther>>>(rest => state => rest(state).Map(read)),
        };

    public Property<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => new(Key, Name, outer => read(outer).Bind(Read)) {
            Help = Help,
            Write = Write.Map<Func<TOuter, T, Fin<TOuter>>>(own => (outer, value) =>
                read(outer).ToFin(Fault.Of(PresentationReason.Missing, Key)).Bind(state => own(state, value)).Bind(next => write(outer, next))),
            Domain = outer => read(outer).Map(Domain).IfNone(() => new Domain<T>.Any()),
            Default = Default.Map<Func<TOuter, Option<T>>>(own => outer => read(outer).Bind(own)),
        };

    public Property<TState, T> Rescaled(Func<TState, double> factor)
        => new(Key, Name, state => Read(state).Bind(value => Domain<T>.Multiplied(value, Times(state, factor)).ToOption())) {
            Help = Help,
            Write = Write.Map<Func<TState, T, Fin<TState>>>(own => (state, value) => Domain<T>.Multiplied(value, 1d / Times(state, factor)).Bind(held => own(state, held))),
            Domain = state => Domain(state).Rescaled(Times(state, factor)),
            Default = Default.Map<Func<TState, Option<T>>>(own => state => own(state).Bind(rest => Domain<T>.Multiplied(rest, Times(state, factor)).ToOption())),
        };

    private double Times(TState state, Func<TState, double> factor) => Domain(state).Times(factor(state)).IfNone(1d);

    public override Seq<TState> Across(TState state, int count) => Domain(state).Spread(Read(state), count).Choose(value => Written(state, value).ToOption());

    public override TResult Open<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();
}

public abstract record Bound(Key Key, string Name) {
    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    public Option<string> Help { get; init; }
    public bool Settable { get; init; }
    public bool Mixed { get; init; }
    public Option<Error> Refused { get; init; }
    public QuantityFormat Format { get => Formatted(s_invariant); init => DisplayFormat = Some(value); }
    internal Option<QuantityFormat> DisplayFormat { get; init; }
    internal double CoordinateScale { get; init; } = 1d;

    internal QuantityFormat Formatted(QuantityFormat fallback) => DisplayFormat.IfNone(fallback).Rescaled(CoordinateScale);

    public abstract bool Changed { get; }

    public abstract Option<string> Text { get; }

    public abstract IO<Unit> Reset { get; }

    public HashSet<StyleState> Marks
        => toHashSet(Seq((Holds: Changed, State: StyleState.Changed), (Holds: Mixed, State: StyleState.Mixed), (Holds: Refused.IsSome, State: StyleState.Refused))
            .Filter(static mark => mark.Holds)
            .Map(static mark => mark.State));

    public static View Blank { get; } = new View.Layers { Style = new(StyleRole.Checkmark) { States = [StyleState.Mixed] } };

    public abstract IO<Unit> Stepped(int steps, Gear gear);

    public abstract TResult Read<TResult>(IShapeReader<TResult> reader);
}

public closed record FieldValue<T> where T : notnull {
    public sealed record Uniform(T Value) : FieldValue<T>;
    public sealed record Mixed(Seq<T> Samples, Option<T> Reference) : FieldValue<T> {
        public Option<(double Low, double High)> Range
            => Samples.Choose(Domain<T>.Number).Filter(double.IsFinite)
                .Fold((Low: double.PositiveInfinity, High: double.NegativeInfinity),
                    static (ends, value) => (double.Min(ends.Low, value), double.Max(ends.High, value))) switch {
                        (double.PositiveInfinity, _) => None,
                        var ends => Some(ends),
                    };
    }

    public sealed record Absent : FieldValue<T>;
}

public sealed record Bound<T>(Key Key, string Name, Option<T> Value, Func<Edit<T>, IO<Unit>> Edited) : Bound(Key, Name) where T : notnull {
    public Domain<T> Domain { get; init; } = new Domain<T>.Any();
    public Option<T> Default { get; init; }
    internal Option<T> Reference { get; init; }
    internal Seq<T> Samples { get; init; }
    internal Option<IO<Unit>> Restored { get; init; }

    public FieldValue<T> ValueState
        => Value.Match<FieldValue<T>>(Some: static value => new FieldValue<T>.Uniform(value),
            None: () => Mixed ? new FieldValue<T>.Mixed(Samples, Reference) : new FieldValue<T>.Absent());

    public override bool Changed => Default.Exists(rest => Some(rest) != Value);

    public override Option<string> Text => Value.Map(value => Domain.Written(Format, value));

    public override IO<Unit> Reset => Restored.IfNone(() => Default.Map(rest => Write(EditPhase.Commit, rest)).IfNone(unitIO));

    public override IO<Unit> Stepped(int steps, Gear gear)
        => steps is 0 || !Settable || Domain is not Domain<T>.Measured
            ? unitIO
            : Edited(new Edit<T>(EditPhase.Step, value => Domain.Nudged(value, steps, gear).IfNone(() => value)));

    public IO<Unit> Write(EditPhase phase, T value) => Edited(Edit.To(phase, value));

    public Bound<TInner> Focused<TInner>(Func<T, Option<TInner>> read, Func<T, TInner, Fin<T>> write) where TInner : notnull
        => new(Key, Name, Value.Bind(read), edit => Edited(edit.In(read, write))) {
            Help = Help,
            Settable = Settable,
            Mixed = Mixed,
            Refused = Refused,
            DisplayFormat = DisplayFormat,
            CoordinateScale = CoordinateScale,
            Default = Default.Bind(read),
            Reference = Reference.Bind(read),
            Samples = Samples.Choose(read),
        };

    public Bound<T> Above(Bound<T> low) => Scaled(scale => low.Value.Bind(Domain<T>.Number).Map(end => scale.Above(end)).IfNone(scale));

    public Bound<T> Below(Bound<T> high) => Scaled(scale => high.Value.Bind(Domain<T>.Number).Map(end => scale.Below(end)).IfNone(scale));

    public Bound<T> Within(double low, double high) => Scaled(scale => scale.Within(low, high));

    private Bound<T> Scaled(Func<Scale, Scale> change)
        => this with {
            Domain = new Domain<T>.Measured(change(Domain switch {
                Domain<T>.Measured { Scale: var scale } => scale,
                Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File => Scale.Free,
            })),
        };

    public Bound<T> Rescaled(double factor)
        => Domain.Times(factor).Map(times => Focused(value => Domain<T>.Multiplied(value, times).ToOption(), (_, value) => Domain<T>.Multiplied(value, 1d / times)) with {
            Domain = Domain.Rescaled(times),
            CoordinateScale = CoordinateScale * factor,
        }).IfNone(this);

    public Bound<T> InBaseCoordinates() => Rescaled(1d / CoordinateScale);

    public override TResult Read<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();

    public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] Bound<T>? other)
        => other is not null && base.Equals(other) && Value == other.Value && Default == other.Default && Domain == other.Domain
            && Reference == other.Reference && Samples == other.Samples;

    public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Value, Default, Domain, Reference, Samples);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Property {
    private static readonly Seq<Scale> s_presets = [Scale.Free, Scale.Count, Scale.Percent, Scale.Length, Scale.Angle];

    // --- [MEMBERS]

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull
        => Of<TState, T>(Chain(member.Body).Map(static Key (link) => new Key.Named(link.Member.Name)));

    public static Property<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>> write) where TState : notnull where T : notnull
        => Of(member) with { Write = write };

    public static Property<TState, T> Of<TState, T>(params Seq<Key> path) where TState : notnull where T : notnull => Walked<TState, T>(new Key.Path(path).Segments);

    private static Property<TState, T> Walked<TState, T>(Seq<Key> path) where TState : notnull where T : notnull
        => Property<TState, T>.s_kept.GetOrAdd(Keyed(path), static (key, held) => new Lazy<Property<TState, T>>(() =>
            new Link<TState, TState>(static state => Some(state), Some<Func<TState, TState, Fin<TState>>>(static (_, next) => next), StateShape.Of<TState>()) {
                Rulings = held.IsEmpty ? [] : [new Ruling<TState, TState>(static state => Some(state), key)],
            }.Walked(key, held) switch {
                Property<TState, T> typed => typed,
                var other => Fault.Of(PresentationReason.Derived, (key, other.GetType())).Throw<Property<TState, T>>(),
            }), path).Value;

    public static Property<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull {
        Property<TState, Option<TInner>> held = Of(outer);
        Property<TState, T> lifted = Of(member).Under<TState>(
            state => held.Read(state).Bind(static inner => inner),
            (state, next) => held.Write.ToFin(Fault.Of(PresentationReason.Derived, held.Key)).Bind(write => write(state, Some(next))));
        return lifted with { Key = lifted.Key.Under(held.Key), Write = held.Write.Bind(_ => lifted.Write) };
    }

    public static Seq<Property<TState>> Derived<TState>() where TState : notnull => Property<TState>.Leaves;

    internal static Key Keyed(LambdaExpression member) => Keyed(Chain(member.Body).Map(static Key (link) => new Key.Named(link.Member.Name)));

    internal static Seq<Property<TState>> Leaves<TState>(StateShape shape, Seq<Key> path, HashSet<Type> opened) where TState : notnull
        => shape switch {
            StateShape.Record { Members: var members } when !opened.Contains(shape.Type) => members.Bind(member => member.Shape switch {
                StateShape.Record => Leaves<TState>(member.Shape, path.Add(member.Key), opened.TryAdd(shape.Type)),
                StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                    or StateShape.Maybe => [member.Shape.Read(new Leaf<TState>(path.Add(member.Key)))],
            }),
            StateShape.Record or StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    // --- [CHAINS]

    private static Seq<MemberExpression> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner } link => Chain(owner).Add(link),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            ParameterExpression => [],
            _ => Fault.Of(PresentationReason.Derived, body).Throw<Seq<MemberExpression>>(),
        };

    private static Key Keyed(Seq<Key> path)
        => path switch {
            { Count: 1 } => path[0],
            _ => new Key.Path(path),
        };

    private sealed record Leaf<TState>(Seq<Key> Path) : IShapeReader<Property<TState>> where TState : notnull {
        public Property<TState> Read<T>() where T : notnull => Of<TState, T>(Path);
    }

    // --- [LINKS]

    private sealed record Link<TState, TOwner>(Func<TState, Option<TOwner>> Read, Option<Func<TState, TOwner, Fin<TState>>> Write, StateShape Shape)
        where TState : notnull where TOwner : notnull {
        internal Seq<Ruling<TState>> Rulings { get; init; }
        internal Option<string> Name { get; init; }
        internal Option<string> Help { get; init; }
        internal Option<TOwner> Default { get; init; }
        internal Option<(double Low, double High)> Range { get; init; }

        internal Property<TState> Walked(Key key, Seq<Key> rest)
            => rest.Head.Match(
                Some: next => Shape.Member(next).Bind(static member => member is StateMember<TOwner> owned ? Some(owned) : None)
                    .Map(member => member.Read(new Step<TState, TOwner>(this, key, rest.Tail)))
                    .IfNone(() => Fault.Of(PresentationReason.Derived, (Shape.Type, next)).Throw<Property<TState>>()),
                None: () => new Property<TState, TOwner>(key, Name.IfNone(() => StateShape.Worded(typeof(TState).Name)), Read) {
                    Help = Help,
                    Write = Write,
                    Domain = Domained(Rulings, Typical<TOwner>(Shape, Range)),
                    Default = Default.IsSome ? Some<Func<TState, Option<TOwner>>>(_ => Default) : None,
                });
    }

    private sealed record Step<TState, TOwner>(Link<TState, TOwner> From, Key Key, Seq<Key> Rest) : IMemberReader<TOwner, Property<TState>>
        where TState : notnull where TOwner : notnull {
        public Property<TState> Read<T>(StateMember<TOwner, T> member) where T : notnull {
            Func<TState, Option<T>> read = state => From.Read(state).Bind(member.Get);
            Option<Link<TState, TOwner>> led = Some(From).Filter(from => from.Shape is StateShape.Record { Lead: var lead } && lead.Exists(held => held.Key == member.Key));
            return new Link<TState, T>(
                read,
                from write in From.Write
                from set in member.Set || (From.Shape is StateShape.Cases { HasPayloads: false, Variants: { IsEmpty: false } variants }
                    && variants.ForAll(variant => variant.Shape.Member(member.Key).Exists(static field => field.Settable))
                        ? Some<Func<TOwner, T, Fin<TOwner>>>((owner, value) => StateShape.Of(owner.GetType()).Member(member.Key)
                            .ToFin(Fault.Of(PresentationReason.Missing, member.Key)).Bind(field => field.Written(owner, value)))
                        : None)
                select new Func<TState, T, Fin<TState>>((state, value) => From.Read(state)
                    .ToFin(Fault.Of(PresentationReason.Missing, Key)).Bind(owner => set(owner, value)).Bind(owner => write(state, owner))),
                member.Shape) {
                Rulings = From.Rulings + (Rest.IsEmpty ? Seq<Ruling<TState>>() : [new Ruling<TState, T>(read, Keyed(Rest))]),
                Name = led.Bind(static from => from.Name) || Some(member.Name),
                Help = led.Bind(static from => from.Help) || member.Help,
                Default = From.Default.Bind(member.Get) || member.Default,
                Range = led.Bind(static from => from.Range) || member.Range,
            }.Walked(Key, Rest);
        }
    }

    private abstract record Ruling<TState> where TState : notnull {
        internal abstract Option<Domain<T>> Ruled<T>(TState state) where T : notnull;
    }

    private sealed record Ruling<TState, TOwner>(Func<TState, Option<TOwner>> Owner, Key Rest) : Ruling<TState> where TState : notnull where TOwner : notnull {
        internal override Option<Domain<T>> Ruled<T>(TState state) => Owner(state).Bind(owner => owner is IDomains held ? held.Ruled<T>(Rest) : None);
    }

    private static Func<TState, Domain<T>> Domained<TState, T>(Seq<Ruling<TState>> rulings, Domain<T> typical) where TState : notnull where T : notnull
        => state => rulings.Choose(ruling => ruling.Ruled<T>(state)).Head.IfNone(typical);

    private static Domain<T> Typical<T>(StateShape shape, Option<(double Low, double High)> range) where T : notnull
        => shape switch {
            StateShape.Value { Notation: var quantity }
                => (quantity.Map(static held => s_presets.Find(preset => preset.Notation == held).IfNone(() => new Scale(held))) || range.Map(static _ => Scale.Free))
                    .Map(scale => range.Map(ends => scale.Within(ends.Low, ends.High)).IfNone(scale))
                    .Map<Domain<T>>(static scale => new Domain<T>.Measured(scale))
                    .IfNone(() => new Domain<T>.Any()),
            StateShape.Choice { Items: var items } => new Domain<T>.Offered(toSeq(items.Map(static item => item.Item).OfType<T>())),
            StateShape.Cases { Instances: var instances } => new Domain<T>.Offered(toSeq(instances.OfType<T>())),
            StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new Domain<T>.Any(),
        };
}
