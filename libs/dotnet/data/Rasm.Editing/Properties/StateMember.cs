using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Reflection;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.SourceGenModel;
using Rasm.Editing.Quantities;
using UnitsNet;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class UnitAttribute(object unit) : Attribute {
    public object Unit { get; } = unit;

    internal UnitKey Key => (Enum)Unit;
}

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class UsualAttribute(double low, double high) : Attribute {
    public double Low { get; } = low;
    public double High { get; } = high;
}

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field | AttributeTargets.Parameter)]
public sealed class StepAttribute(double size) : Attribute {
    public double Size { get; } = size;
}

// --- [MEMBERS]

public abstract record StateMember {
    internal ITypeShape Source { get; }

    public Key Key { get; }
    public string Name { get; }
    public StateShape Shape => StateShape.Of(Source);
    public Option<string> Help { get; init; }
    public bool Identifies { get; init; }
    public Option<(double Low, double High)> Range { get; internal init; }
    [Description("Ends of the range that are themselves refused")] public (bool Low, bool High) Excluded { get; internal init; }
    public Option<(double Low, double High)> Usual { get; internal init; }
    public Option<double> Step { get; internal init; }
    public Option<UnitsNet.UnitKey> Unit { get; internal init; }
    public bool Measures => Range.IsSome || Usual.IsSome || Step.IsSome || Unit.IsSome;

    private protected StateMember(Key key, string name, ITypeShape shape) => (Key, Name, Source) = (key, name, shape);

    public abstract bool Settable { get; }

    public abstract Type Owner { get; }

    public abstract Option<object> Fallback { get; }

    public abstract Option<object> Held(object owner);

    internal abstract Fin<TState> Written<TState>(TState owner, object value) where TState : notnull;

    internal Option<Scale> Measured(Option<Notation> quantity)
        => (Unit.Map(Scale.Storing) || quantity.Map(Scale.Of) || (Measures ? Some(Scale.Free) : None))
            .Map(scale => Range.Map(ends => scale.Within(new Limit(ends.Low) { Excluded = Excluded.Low }, new Limit(ends.High) { Excluded = Excluded.High })).IfNone(scale))
            .Map(scale => Step.Map(step => scale with { Step = step }).IfNone(scale) with { Usual = Usual || scale.Usual });
}

internal interface IMemberReader<TOwner, TResult> where TOwner : notnull {
    public TResult Read<T>(StateMember<TOwner, T> member) where T : notnull;
}

internal interface IMember<TOwner> where TOwner : notnull {
    public TResult Read<TResult>(IMemberReader<TOwner, TResult> reader);
}

public sealed record StateMember<TOwner, T> : StateMember, IMember<TOwner> where TOwner : notnull where T : notnull {
    private readonly Lazy<Option<T>> _fallback;

    public Func<TOwner, Option<T>> Get { get; init; } = static _ => None;
    public Option<Func<TOwner, T, Fin<TOwner>>> Set { get; init; }
    public Option<T> Default { get => _fallback.Value; init => _fallback = new(value); }

    internal StateMember(Key key, string name, ITypeShape shape, Seq<IGenericCustomAttributeProvider> attributes,
        Func<Option<T>> fallback) : base(key, StateShape.Titled(attributes, name), shape) {
        _fallback = new(fallback);
        Help = StateShape.Stated<DescriptionAttribute>(attributes).Map(static held => held.Description);
        Range = StateShape.Stated<RangeAttribute>(attributes).Bind(static held => Try.lift(() => (End(held.Minimum), End(held.Maximum))).Run().ToOption());
        Excluded = StateShape.Stated<RangeAttribute>(attributes).Map(static held => (held.MinimumIsExclusive, held.MaximumIsExclusive)).IfNone((false, false));
        Usual = StateShape.Stated<UsualAttribute>(attributes).Map(static held => (held.Low, held.High));
        Step = StateShape.Stated<StepAttribute>(attributes).Map(static held => held.Size);
        Unit = StateShape.Stated<UnitAttribute>(attributes).Map(static held => held.Key);
        Identifies = StateShape.Stated<KeyAttribute>(attributes).IsSome;

        static double End(object stated)
            => stated switch {
                int.MinValue or (double and <= float.MinValue) => double.NegativeInfinity,
                int.MaxValue or (double and >= float.MaxValue) => double.PositiveInfinity,
                _ => Convert.ToDouble(stated, CultureInfo.InvariantCulture),
            };
    }

    public override bool Settable => Set.IsSome;

    public override Type Owner => typeof(TOwner);

    public override Option<object> Fallback => Default.Map(static object (held) => held);

    public override Option<object> Held(object owner) => owner is TOwner typed ? Get(typed).Map(static object (held) => held) : None;

    public Fin<TOwner> Write(TOwner owner, T value) => Set.ToFin(Fault.Of(EditingReason.ReadOnly, Key)).Bind(set => set(owner, value));

    TResult IMember<TOwner>.Read<TResult>(IMemberReader<TOwner, TResult> reader) => reader.Read(this);

    internal override Fin<TState> Written<TState>(TState owner, object value)
        => owner is TOwner target && value is T held
            ? Write(target, held).Bind<TState>(made => made is TState next ? next : Fault.Of(EditingReason.Unfit, Name))
            : Fault.Of(EditingReason.Unfit, Name);
}

// --- [CONSTRUCTION]

internal delegate Fin<LanguageExt.Unit> Assignment<TArgs>(ref TArgs args, bool stated, object? value);

internal sealed record Argument(Key Key, IParameterShape Shape, Option<IPropertyShape> Property) {
    internal bool Reads(IPropertyShape property) => Property.Exists(held => ReferenceEquals(held, property));

    internal bool Returns => Property.Exists(held => held.PropertyType.Type == Shape.ParameterType.Type);
}

file sealed record Assigning<TArgs>(Argument Slot) : IShapeReader<Assignment<TArgs>> where TArgs : IArgumentState {
    public Assignment<TArgs> Read<TValue>() where TValue : notnull {
        Setter<TArgs, TValue?> set = ((IParameterShape<TArgs, TValue?>)Slot.Shape).GetSetter();
        return (ref args, stated, value) => (stated || !Slot.Shape.HasDefaultValue ? value : Slot.Shape.DefaultValue) switch {
            TValue direct => Set(ref args, direct),
            null when stated => Set(ref args, default),
            null when StateShape.Of(Slot.Shape.ParameterType) is StateShape.Maybe { Empty: var empty } => Set(ref args, empty() is TValue none ? none : default),
            null when Slot.Shape.IsRequired => Fault.Of(EditingReason.Missing, Slot.Key),
            null => unit,
            var held when StateShape.Of(Slot.Shape.ParameterType) is StateShape.Maybe { Lifted: var lift } && lift(held).ValueUnsafe() is TValue lifted => Set(ref args, lifted),
            _ => Fault.Of(EditingReason.Unfit, Slot.Key),
        };

        Fin<LanguageExt.Unit> Set(ref TArgs args, TValue? value) {
            set(ref args, value);
            return unit;
        }
    }
}

internal abstract record Making(Seq<Argument> Arguments) {
    internal Lazy<Seq<StateMember>> ResolvedParameters { get; init; } = new(static () => []);
    internal Seq<StateMember> Parameters => ResolvedParameters.Value;
}

internal abstract record Making<T>(Seq<Argument> Arguments) : Making(Arguments) {
    internal abstract Fin<T> Run(Seq<(bool Stated, object? Value)> values);

    [Description("A value with no argument set, from which a member reads its own initializer")]
    internal abstract Fin<T> Bare();

    internal Fin<T> Made(Seq<Option<object>> values) => Run(values.Map(static value => (value.IsSome, value.ValueUnsafe())));

    internal Option<Func<TValue, Fin<T>>> Factory<TValue>()
        => Arguments is [{ Shape.ParameterType.Type: var key }] && key == typeof(TValue) ? Some<Func<TValue, Fin<T>>>(value => Run([(true, value)])) : None;

    internal Option<Func<T, TValue, Fin<T>>> Rebuilder<TValue>(IPropertyShape property, Func<Key, T, Option<object>> held)
        => Arguments.Exists(argument => argument.Reads(property)) && Arguments.ForAll(argument => argument.Reads(property) || argument.Returns)
            ? Some<Func<T, TValue, Fin<T>>>((owner, value) => Run(Arguments.Map(argument => (true, argument.Reads(property) ? value : held(argument.Key, owner).ValueUnsafe()))))
            : None;
}

internal sealed record MakingConstant<T>(T Value) : Making<T>([]) {
    internal override Fin<T> Run(Seq<(bool Stated, object? Value)> values) => Value;

    internal override Fin<T> Bare() => Value;
}

internal sealed record Making<T, TArgs>(Seq<Argument> Arguments, Lazy<Func<TArgs>> Start, Lazy<Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>> Finish)
    : Making<T>(Arguments) where TArgs : IArgumentState {
    private readonly Lazy<Seq<Assignment<TArgs>>> _assignments = new(() =>
        Arguments.Map(static argument => StateShape.Opened(argument.Shape.ParameterType, new Assigning<TArgs>(argument))).Strict());

    internal override Fin<T> Run(Seq<(bool Stated, object? Value)> values) => Construct(Some(values));

    internal override Fin<T> Bare() => Construct(None);

    private Fin<T> Construct(Option<Seq<(bool Stated, object? Value)>> values)
        => Try.lift(Fin<T> () => {
            TArgs args = Start.Value();
            try {
                return values.Match<Fin<LanguageExt.Unit>>(
                    Some: supplied => _assignments.Value.Zip(supplied).FoldM(unit, (_, row) => row.First(ref args, row.Second.Stated, row.Second.Value)).As(),
                    None: static () => unit) switch {
                        Fin<LanguageExt.Unit>.Fail { Error: var error } => error,
                        _ when values.IsSome && !args.AreRequiredArgumentsSet => Fault.Of(EditingReason.Missing, typeof(T)),
                        _ => Finish.Value switch {
                            Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>.Left(var invoke) => invoke(ref args),
                            Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>.Right(var construct) => construct(ref args),
                            _ => Fault.Of(EditingReason.Unfit, typeof(T)),
                        },
                    };
            } finally {
                args.Return();
            }
        }).Run();
}

internal sealed record MemberOpening<TOwner>(Key Key, string Name, ITypeShape Shape, Option<IPropertyShape> Property, Seq<Argument> Related,
    Seq<Making<TOwner>> Makers, Func<Key, TOwner, Option<object>> Held, Func<Option<TOwner>> Seed) : IShapeReader<StateMember> where TOwner : notnull {
    public StateMember Read<T>() where T : notnull {
        Option<IPropertyShape<TOwner, T>> property = Property.Bind(static held => held is IPropertyShape<TOwner, T> typed ? Some(typed) : None);
        Func<TOwner, Option<T>> get = property.Match<Func<TOwner, Option<T>>>(
            Some: held => {
                Lazy<Getter<TOwner, T>> read = new(held.GetGetter);
                return owner => Optional(read.Value(ref owner));
            },
            None: static () => static _ => None);
        return new StateMember<TOwner, T>(Key, Name, Shape,
            [.. Property.Map(static held => held.AttributeProvider).ToSeq(), .. Related.Map(static argument => argument.Shape.AttributeProvider)],
            () => property.Bind(_ => Seed()).Bind(get)
                || Related.Choose(static argument => argument.Shape is { HasDefaultValue: true, DefaultValue: T stated } ? Some(stated) : None).Head
                || property.Bind(held => Makers.Find(make => make.Arguments.Exists(argument =>
                        argument.Reads(held) && argument.Shape is { Kind: ParameterKind.MemberInitializer, IsRequired: false })))
                    .Bind(make => Try.lift(() => make.Bare().ToOption().Bind(get)).Run().ToOption().Bind(identity))) {
            Get = get,
            Set = property.Bind(held => Makers.Choose(make => make.Rebuilder<T>(held, Held)).Head
                || (typeof(TOwner).IsValueType && held is { HasSetter: true, IsSetterPublic: true }
                    ? Some(BuildValueSetter(held))
                    : None)
                || (typeof(TOwner).IsAbstract ? BuildCopier(held) : None)),
        };

        static Func<TOwner, T, Fin<TOwner>> BuildValueSetter(IPropertyShape<TOwner, T> held) {
            Lazy<Setter<TOwner, T>> write = new(held.GetSetter);
            return (owner, value) => Try.lift(() => {
                write.Value(ref owner, value);
                return owner;
            }).Run();
        }

        static Option<Func<TOwner, T, Fin<TOwner>>> BuildCopier(IPropertyShape<TOwner, T> held)
            => from copy in Optional(typeof(TOwner).GetMethod("<Clone>$")).Map(static method => method.CreateDelegate<Func<TOwner, TOwner>>())
               from write in (held.MemberInfo is PropertyInfo { SetMethod: { IsPublic: true } setter } ? Some(setter) : None)
                   .Map(static method => method.CreateDelegate<Action<TOwner, T>>())
               select new Func<TOwner, T, Fin<TOwner>>((owner, value) => Try.lift(() => {
                   TOwner copied = copy(owner);
                   write(copied, value);
                   return copied;
               }).Run());
    }
}

internal sealed class Walk(IObjectTypeShape shape, Option<StateShape> known) : TypeShapeVisitor, IShapeReader<StateShape> {
    private readonly IObjectTypeShape _shape = shape;
    private readonly Seq<IPropertyShape> _properties = toSeq(shape.Properties).Filter(static held => held is { HasGetter: true, IsGetterPublic: true }).Strict();

    public StateShape Read<T>() where T : notnull {
        Seq<object> methods = toSeq(_shape.Methods).Choose(method => Optional(method.Accept(this))).Strict();
        Seq<Making<T>> factories = toSeq(methods.OfType<Making<T>>().OrderByDescending(static make => make.Arguments.Count)).Strict();
        Option<Making<T>> constructed = Optional(_shape.Constructor?.Accept(this) as Making<T>);
        Option<Making<T>> recorded = constructed.Filter(static make => !make.Arguments.IsEmpty && make.Arguments.ForAll(static argument => argument.Property.IsSome));
        Seq<Making<T>> makers = factories + constructed.ToSeq();
        Seq<Making<T>> rebuilding = recorded.ToSeq() + factories;
        Option<Func<Option<T>>> declared = toSeq(methods.OfType<Func<Option<T>>>()).Head
            || (_shape.Provider is ReflectionTypeShapeProvider
                ? Optional(typeof(T).GetProperty(nameof(ReflectionTypeShapeProvider.Default), BindingFlags.Public | BindingFlags.Static))
                    .Filter(static held => held.PropertyType == typeof(T))
                    .Bind(static held => Optional(held.GetMethod))
                    .Map(static getter => getter.CreateDelegate<Func<T>>())
                    .Map<Func<Option<T>>>(static read => () => Optional(read()))
                : None);
        Lazy<Option<T>> defaults = new(Seeded);
        HashMap<Key, IPropertyShape> properties = toHashMap(_properties.Map<(Key, IPropertyShape)>(static property => (new Key.Named(property.Name), property)));
        ConcurrentDictionary<Key, Lazy<StateMember>> members = new();
        return known.IfNone(() => recorded.Match<StateShape>(
            Some: _ => new StateShape.Record(_properties.Choose(held => Find(new Key.Named(held.Name)))) {
                Source = _shape,
                Make = Joined(recorded),
                Seeded = () => Seeded().Map(static object (held) => held),
                Lead = StateShape.Stated<DefaultPropertyAttribute>([_shape.AttributeProvider]).Bind(static held => Optional(held.Name)).Bind(name => Find(new Key.Named(name))),
            },
            None: () => new StateShape.Value(Type.GetTypeCode(typeof(T)) switch {
                >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Notation,
                >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Notation,
                _ => Option<Notation>.None,
            }) {
                Source = _shape,
                Members = factories.Head.Map(make => make.Arguments.Choose(argument => argument.Property.Bind(_ => Find(argument.Key)))).IfNone(Seq<StateMember>()),
                Make = Joined(factories.Head || constructed),
                Seeded = () => Seeded().Map(static object (held) => held),
            })) with { Member = Find, Factories = factories.Map(static Making (make) => make), Key = StateShape.KeyOf(_shape) };

        Option<T> Seeded() => declared.Bind(static read => read())
            || makers.Choose(static make => make.Made(make.Arguments.Map(static _ => Option<object>.None)).ToOption()).Head;

        Option<StateMember> Find(Key key) => properties.Find(key).Map(property =>
            members.GetOrAdd<(IPropertyShape Property, Func<Key, IPropertyShape, Lazy<StateMember>> Open)>(
                key, static (named, state) => state.Open(named, state.Property), (property, Open)).Value);

        Lazy<StateMember> Open(Key named, IPropertyShape property)
            => new(() => Member(named, property.Name, property.PropertyType, Some(property), makers.Bind(static make => make.Arguments).Filter(argument => argument.Reads(property))));

        StateMember Member(Key key, string name, ITypeShape type, Option<IPropertyShape> property, Seq<Argument> related)
            => StateShape.Opened(type, new MemberOpening<T>(key, name, type, property, related, rebuilding, (at, owner) => Find(at).Bind(member => member.Held(owner)), () => defaults.Value));

        Option<Making> Joined(Option<Making<T>> making) => making.Map<Making>(make => make with {
            ResolvedParameters = new(() => make.Arguments.Map(argument => argument.Property.Bind(_ => Find(argument.Key))
                .IfNone(() => Member(argument.Key, argument.Shape.Name, argument.Shape.ParameterType, None, [argument]))).Strict()),
        });
    }

    public override object? VisitConstructor<TDeclaringType, TArgumentState>(IConstructorShape<TDeclaringType, TArgumentState> constructorShape, object? state = null)
        => constructorShape.Parameters.Count is 0
            ? new Making<TDeclaringType, EmptyArgumentState>([], new(static () => static () => EmptyArgumentState.Instance),
                new(() => {
                    Func<TDeclaringType> make = constructorShape.GetDefaultConstructor();
                    return new Constructor<EmptyArgumentState, Fin<TDeclaringType>>((ref _) => make());
                }))
            : new Making<TDeclaringType, TArgumentState>(Slots(constructorShape.Parameters),
                new(constructorShape.GetArgumentStateConstructor),
                new(() => constructorShape.GetParameterizedConstructor()));

    public override object? VisitMethod<TDeclaringType, TArgumentState, TResult>(IMethodShape<TDeclaringType, TArgumentState, TResult> methodShape, object? state = null) {
        return methodShape switch {
            { IsStatic: true, IsAsync: false, Parameters.Count: 0 } when typeof(TResult) == typeof(TDeclaringType) => Seed(Factory()),
            { IsStatic: true, IsAsync: false } when typeof(TResult) == typeof(Fin<TDeclaringType>) => Factory(),
            _ => null,
        };

        static Func<Option<TDeclaringType>> Seed(Making<TDeclaringType, TArgumentState> make) => () => make.Made([]).ToOption();

        Making<TDeclaringType, TArgumentState> Factory()
            => new(Slots(methodShape.Parameters), new(methodShape.GetArgumentStateConstructor),
                new(() => {
                    MethodInvoker<TDeclaringType?, TArgumentState, TResult> invoke = methodShape.GetMethodInvoker();
                    return new Constructor<TArgumentState, Fin<TDeclaringType>>((ref args) => {
                        TDeclaringType? target = default;
                        return invoke(ref target, ref args) switch {
                            { IsCompletedSuccessfully: true, Result: Fin<TDeclaringType> outcome } => outcome,
                            { IsCompletedSuccessfully: true, Result: TDeclaringType made } => made,
                            _ => Fault.Of(EditingReason.Unfit, typeof(TDeclaringType)),
                        };
                    });
                }));
    }

    private Seq<Argument> Slots(IReadOnlyList<IParameterShape> parameters)
        => toSeq(parameters).Map(parameter => {
            Seq<IPropertyShape> fits = _properties.Filter(held => string.Equals(held.Name, parameter.Name, StringComparison.OrdinalIgnoreCase)
                && parameter.ParameterType.Type.IsAssignableFrom(held.PropertyType.Type)).Strict();
            Option<IPropertyShape> property = fits.Find(held => string.Equals(held.Name, parameter.Name, StringComparison.Ordinal)) || (fits.Count is 1 ? fits.Head : None);
            return new Argument(new Key.Named(property.Map(static held => held.Name).IfNone(parameter.Name)), parameter, property);
        }).Strict();
}
