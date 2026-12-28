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

internal delegate Fin<TResult> Step<TArgs, in TInput, TResult>(ref TArgs args, TInput input);

internal record Argument(Key Key, IParameterShape Shape, Option<IPropertyShape> Property) {
    internal Option<object> Default => Shape.HasDefaultValue ? Optional(Shape.DefaultValue) : None;

    internal bool Reads(IPropertyShape property) => Property.Exists(held => ReferenceEquals(held, property));
}

internal sealed record Argument<T, TArgs> : Argument, IShapeReader<(Step<TArgs, Option<object>, LanguageExt.Unit> Put, Option<Step<TArgs, T, LanguageExt.Unit>> Copy)>
    where TArgs : IArgumentState {
    private readonly Lazy<(Step<TArgs, Option<object>, LanguageExt.Unit> Put, Option<Step<TArgs, T, LanguageExt.Unit>> Copy)> _bindings;

    internal Step<TArgs, Option<object>, LanguageExt.Unit> Put => _bindings.Value.Put;
    internal Option<Step<TArgs, T, LanguageExt.Unit>> Copy => _bindings.Value.Copy;
    internal bool HasCopy => Property.Exists(held => held.PropertyType.Type == Shape.ParameterType.Type);

    internal Argument(Argument link) : base(link) => _bindings = new(() => StateShape.Opened(Shape.ParameterType, this));

    internal Step<TArgs, TInput, LanguageExt.Unit> Assigned<TInput, TValue>(Func<TInput, TValue> read)
        => Shape is IParameterShape<TArgs, TValue> typed
            ? Assign(typed.GetSetter(), read)
            : (ref args, input) => Put(ref args, Optional<object>(read(input)));

    private static Step<TArgs, TInput, LanguageExt.Unit> Assign<TInput, TValue>(Setter<TArgs, TValue> set, Func<TInput, TValue> read)
        => (ref args, input) => {
            set(ref args, read(input));
            return unit;
        };

    public (Step<TArgs, Option<object>, LanguageExt.Unit> Put, Option<Step<TArgs, T, LanguageExt.Unit>> Copy) Read<TValue>() where TValue : notnull {
        Setter<TArgs, TValue?> set = ((IParameterShape<TArgs, TValue?>)Shape).GetSetter();
        return (
            (ref args, given) => (given || Default).ValueUnsafe() switch {
                TValue direct => Set(ref args, direct),
                null when StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Empty: var empty } => Set(ref args, empty() is TValue none ? none : default),
                null when Shape.IsRequired => Fault.Of(EditingReason.Missing, Key),
                null => unit,
                var held when StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Lifted: var lift } && lift(held).ValueUnsafe() is TValue lifted => Set(ref args, lifted),
                _ => Fault.Of(EditingReason.Unfit, Key),
            },
            Property.Bind(static held => held is IPropertyShape<T, TValue> typed ? Some(typed.GetGetter()) : None)
                .Map<Step<TArgs, T, LanguageExt.Unit>>(get => (ref args, owner) => Set(ref args, get(ref owner))));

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
    internal abstract Fin<T> Made(Seq<Option<object>> values);

    internal abstract Option<Func<T, TValue, Fin<T>>> Rebuilder<TValue>(IPropertyShape property);

    internal abstract Option<Func<TValue, Fin<T>>> Factory<TValue>();
}

internal sealed record MakingConstant<T>(T Value) : Making<T>([]) {
    internal override Fin<T> Made(Seq<Option<object>> values) => Value;

    internal override Option<Func<T, TValue, Fin<T>>> Rebuilder<TValue>(IPropertyShape property) => None;

    internal override Option<Func<TValue, Fin<T>>> Factory<TValue>() => None;
}

internal sealed record Making<T, TArgs>(Seq<Argument<T, TArgs>> Slots, Lazy<Func<TArgs>> Start,
    Lazy<Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>> Finish)
    : Making<T>(Slots.Map(static Argument (held) => held)) where TArgs : IArgumentState {
    internal override Fin<T> Made(Seq<Option<object>> values)
        => Run(Slots.Zip(values).Map<Step<TArgs, LanguageExt.Unit, LanguageExt.Unit>>(static row => (ref args, _) => row.First.Put(ref args, row.Second)), unit);

    internal override Option<Func<T, TValue, Fin<T>>> Rebuilder<TValue>(IPropertyShape property)
        => Slots.Exists(slot => slot.Reads(property)) && Slots.ForAll(slot => slot.Reads(property) || slot.HasCopy)
            ? Some(BuildRebuilder<TValue>(property))
            : None;

    private Func<T, TValue, Fin<T>> BuildRebuilder<TValue>(IPropertyShape property) {
        Lazy<Option<Seq<Step<TArgs, (T Owner, TValue Value), LanguageExt.Unit>>>> steps = new(() =>
            Slots.Traverse(slot => slot.Reads(property)
                ? Some(slot.Assigned<(T Owner, TValue Value), TValue>(static input => input.Value))
                : slot.Copy.Map<Step<TArgs, (T Owner, TValue Value), LanguageExt.Unit>>(static copy => (ref args, input) => copy(ref args, input.Owner))).As()
                .Map(static built => built.Strict()));
        return (owner, value) => steps.Value.Match(
            Some: built => Run(built, (owner, value)),
            None: static () => Fault.Of(EditingReason.Unfit, typeof(T)));
    }

    internal override Option<Func<TValue, Fin<T>>> Factory<TValue>()
        => Slots is [{ Shape.ParameterType.Type: var key } slot] && key == typeof(TValue)
            ? Some(BuildFactory<TValue>(slot))
            : None;

    private Func<TValue, Fin<T>> BuildFactory<TValue>(Argument<T, TArgs> slot) {
        Lazy<Step<TArgs, TValue, LanguageExt.Unit>> step = new(() => slot.Assigned<TValue, TValue>(static held => held));
        return value => Run([step.Value], value);
    }

    private Fin<T> Run<TInput>(Seq<Step<TArgs, TInput, LanguageExt.Unit>> steps, TInput input)
        => Try.lift(() => {
            TArgs args = Start.Value();
            try {
                return steps.FoldM(unit, (_, step) => step(ref args, input)).As() switch {
                    Fin<LanguageExt.Unit>.Fail { Error: var error } => error,
                    _ when args.AreRequiredArgumentsSet => Finish.Value switch {
                        Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>.Left(var invoke) => invoke(ref args),
                        Either<Constructor<TArgs, Fin<T>>, Constructor<TArgs, T>>.Right(var construct) => construct(ref args),
                        _ => Fault.Of(EditingReason.Unfit, typeof(T)),
                    },
                    _ => Fault.Of(EditingReason.Missing, typeof(T)),
                };
            } finally {
                args.Return();
            }
        }).Run();
}

internal sealed record MemberOpening<TOwner>(Key Key, string Name, ITypeShape Shape, Option<IPropertyShape> Property, Seq<Argument> Related,
    Seq<Making<TOwner>> Makers, Func<Option<TOwner>> Seed) : IShapeReader<StateMember> where TOwner : notnull {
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
            () => property.Bind(_ => Seed()).Bind(get) || Related.Choose(static argument => argument.Default.Bind(static held => held is T typed ? Some(typed) : None)).Head) {
            Get = get,
            Set = property.Bind(held => Makers.Choose(make => make.Rebuilder<T>(held)).Head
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
        HashMap<Key, Lazy<StateMember>> members = toHashMap(_properties.Map<(Key, Lazy<StateMember>)>(property => (new Key.Named(property.Name),
            new(() => Member(new Key.Named(property.Name), property.Name, property.PropertyType, Some(property),
                makers.Bind(static make => make.Arguments).Filter(argument => argument.Reads(property)))))));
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

        Option<StateMember> Find(Key key) => members.Find(key).Map(static held => held.Value);

        StateMember Member(Key key, string name, ITypeShape type, Option<IPropertyShape> property, Seq<Argument> related)
            => StateShape.Opened(type, new MemberOpening<T>(key, name, type, property, related, rebuilding, () => defaults.Value));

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
            : new Making<TDeclaringType, TArgumentState>(Slots<TDeclaringType, TArgumentState>(constructorShape.Parameters),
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
            => new(Slots<TDeclaringType, TArgumentState>(methodShape.Parameters), new(methodShape.GetArgumentStateConstructor),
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

    private Seq<Argument<T, TArgs>> Slots<T, TArgs>(IReadOnlyList<IParameterShape> parameters) where TArgs : IArgumentState
        => toSeq(parameters).Map(parameter => {
            Seq<IPropertyShape> fits = _properties.Filter(held => string.Equals(held.Name, parameter.Name, StringComparison.OrdinalIgnoreCase)
                && parameter.ParameterType.Type.IsAssignableFrom(held.PropertyType.Type)).Strict();
            Option<IPropertyShape> property = fits.Find(held => string.Equals(held.Name, parameter.Name, StringComparison.Ordinal)) || (fits.Count is 1 ? fits.Head : None);
            return new Argument<T, TArgs>(new Argument(new Key.Named(property.Map(static held => held.Name).IfNone(parameter.Name)), parameter, property));
        }).Strict();
}
