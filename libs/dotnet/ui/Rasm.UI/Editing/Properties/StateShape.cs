using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.UI.Editing.Quantities;
using Thinktecture.Internal;

namespace Rasm.UI.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IShapeReader<TResult> {
    public TResult Read<T>() where T : notnull;
}

public interface IMemberReader<TOwner, TResult> where TOwner : notnull {
    public TResult Read<T>(StateMember<TOwner, T> member) where T : notnull;
}

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record StateShape {

    // --- [SHAPES]

    private static readonly ConcurrentDictionary<Type, Lazy<StateShape>> s_shapes = new();
    private static readonly Shaping s_shaping = new();

    public required ITypeShape Source { get; init; }
    internal Option<Making> Make { get; init; }
    internal Func<Option<object>> Seeded { get; init; } = static () => None;
    internal Func<Key, Option<StateMember>> Member { get; init; } = static _ => None;
    internal Seq<Making> Factories { get; init; }
    public Option<StateShape> Key { get; init; }

    public Type Type => Source.Type;

    public static StateShape Of<T>() where T : notnull
        => Shaped(typeof(T), static () => TypeShapeResolver.ResolveDynamic<T>() ?? ReflectionTypeShapeProvider.Default.GetTypeShape<T>());

    public static StateShape Of(Type type) => Shaped(type, () => ReflectionTypeShapeProvider.Default.GetTypeShape(type));

    internal static StateShape Of(ITypeShape shape) => Shaped(shape.Type, () => shape);

    private static StateShape Shaped(Type type, Func<ITypeShape> source)
        => s_shapes.GetOrAdd(type, static (_, made) => new Lazy<StateShape>(() => made().Accept(s_shaping) switch {
            StateShape shape => shape,
            var other => Fault.Of(UIReason.Derived, other).Throw<StateShape>(),
        }), source).Value;

    public TResult Read<TResult>(IShapeReader<TResult> reader)
        => Source.Invoke(new Opening<TResult>(reader)) is TResult result ? result : Fault.Of(UIReason.Derived, (Type, typeof(TResult))).Throw<TResult>();

    // --- [NAMES]

    [GeneratedRegex(@"(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})")]
    private static partial Regex Boundaries { get; }

    public static string Worded(string name) => Boundaries.Replace(name, " ");

    public Option<string> Named(object value)
        => this switch {
            Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name),
            Cases cased => cased.Unmarshal(value).Bind(row => cased.Variants.At(row.Index)).Map(static held => held.Name),
            Value or Record or Sequence or Mapping or Maybe => None,
        };

    internal static Option<TAttribute> Stated<TAttribute>(Seq<ICustomAttributeProvider> sources) where TAttribute : Attribute
        => sources.Choose(static source => toSeq(source.GetCustomAttributes(typeof(TAttribute), inherit: true).OfType<TAttribute>()).Head).Head;

    internal static string Titled(Seq<ICustomAttributeProvider> sources, string name)
        => Stated<DisplayAttribute>(sources).Bind(static held => Optional(held.GetName())).IfNone(() => Worded(name));

    // --- [CONSTRUCTION]

    public Seq<StateMember> Stored
        => this switch {
            Record { Members: var members } => members.Filter(static member => member.Settable),
            Value { Members: var members } => members.Filter(static member => member.Settable),
            Choice or Cases or Sequence or Mapping or Maybe => [],
        };

    public Seq<StateMember> Parameters => Make.Map(static make => make.Parameters).IfNone([]);

    public static Option<CollectionForm<T, TElement>> Collection<T, TElement>() where T : notnull
        => Of<T>() is Sequence { Collected: CollectionForm<T, TElement> typed } ? Some(typed) : None;

    public static Option<KeyForm<T, TKey>> Keys<T, TKey>() where T : notnull where TKey : notnull => Keying<T, TKey>.Form;

    public Option<Func<TKey, Fin<T>>> Factory<T, TKey>() where T : notnull
        => Factories.Choose(static make => make is Making<T> { Arguments: [{ Parameter.Type: var key }] } typed && key == typeof(TKey) ? Some(typed) : None)
            .Head
            .Map(static make => new Func<TKey, Fin<T>>(make.Made));

    public Fin<T> Built<T>(Func<StateMember, Option<object>> member) where T : notnull
        => from make in Make.Bind(static held => held is Making<T> typed ? Some(typed) : None).ToFin(Fault.Of(UIReason.Missing, Type))
           from made in make.Built(member)
           from whole in Stored
               .Filter(held => !make.Parameters.Exists(parameter => parameter.Key == held.Key))
               .Choose(held => member(held).Map(value => (Member: held, Value: value)))
               .FoldM(made, static (owner, row) => row.Member is StateMember<T> owned ? owned.Written(owner, row.Value) : Fault.Of(UIReason.Unfit, row.Member.Name))
               .As()
           select whole;

    // --- [CASES]

    public sealed record Value(Option<Dimension> Dimension) : StateShape {
        public Seq<StateMember> Members { get; internal init; }
    }

    public sealed record Choice(Seq<(string Name, string Identifier, object Item)> Items) : StateShape;

    public sealed record Record(Seq<StateMember> Members) : StateShape {
        public Option<StateMember> Lead { get; internal init; }
    }

    public sealed record Cases(Seq<(string Name, StateShape Shape)> Variants) : StateShape {
        public Seq<object> Instances { get; internal init; }
        internal Option<Marshaling> Marshaling { get; init; }

        public bool HasPayloads => Variants.Exists(variant => !variant.Shape.Type.IsAssignableTo(Type));

        public Option<(int Index, object Payload)> Unmarshal(object value)
            => Marshaling.Match(
                Some: held => held.Unmarshal(value),
                None: () => Variants.Map(static (held, index) => (held.Shape.Type, Index: index)).Find(row => row.Type.IsInstanceOfType(value)).Map(row => (row.Index, value)));

        public Option<object> Marshal(int index, object payload)
            => Marshaling.Match(
                Some: held => held.Marshal(index, payload),
                None: () => Variants.At(index).Filter(held => held.Shape.Type.IsInstanceOfType(payload)).Map(_ => payload));
    }

    public sealed record Sequence(StateShape Element) : StateShape {
        public bool Set { get; init; }
        public required Collected Collected { get; init; }
    }

    public sealed record Mapping(StateShape Index, StateShape Element) : StateShape {
        public required Indexed Indexed { get; init; }
    }

    public sealed record Maybe(StateShape Inner) : StateShape {
        public Option<object> Instance { get; internal init; }
        internal Option<Optioned> Optional { get; init; }
    }

    // --- [VISITOR]

    private sealed class Shaping : TypeShapeVisitor {
        public override object? VisitObject<T>(IObjectTypeShape<T> objectShape, object? state = null) {
            Facts<T> facts = Looked(objectShape);
            return Attached(Optional(MetadataLookup.Find(typeof(T))).Bind(metadata => metadata.Switch(
                    (ITypeShape)objectShape,
                    keyedValueObject: static (shape, held) => Some(Of(held.KeyType) with { Source = shape }),
                    keyedSmartEnum: static (shape, held) => Some<StateShape>(Chosen(shape, toSeq(held.Items.Value).Map(static item => (item.Identifier, item.Item)))),
                    adHocUnion: static (_, _) => Option<StateShape>.None,
                    complexValueObject: static (_, _) => Option<StateShape>.None,
                    keylessSmartEnum: static (shape, held) => Some<StateShape>(Chosen(shape, toSeq(held.Items.Value).Map(static item => (item.Identifier, item.Item)))),
                    regularUnion: static (shape, held) => Some<StateShape>(Cased(shape, toSeq(held.TypeMembers).Filter(static member => !member.IsAbstract).Map(Of), None))))
                .IfNone(() => typeof(T) switch {
                    { IsConstructedGenericType: true } optional when optional.GetGenericTypeDefinition() == typeof(Option<>)
                        => Of(optional.GenericTypeArguments[0]).Read(new Optioning<T>(objectShape)),
                    var quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                        => new Value(new Dimension.Physical(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.Value)) { Source = objectShape },
                    var day when day == typeof(NodaTime.LocalDate) => new Value(new Dimension.Time(NodaTime.Duration.FromDays(1))) { Source = objectShape },
                    var time when time.Assembly == typeof(NodaTime.Duration).Assembly => new Value(new Dimension.Time(NodaTime.Duration.FromSeconds(1))) { Source = objectShape },
                    _ when Closed(typeof(T)) is { IsEmpty: false } cases => Cased(objectShape, cases.Map(Of), None),
                    _ => Membered(objectShape, facts),
                }), facts);
        }

        public override object? VisitEnum<TEnum, TUnderlying>(IEnumTypeShape<TEnum, TUnderlying> enumShape, object? state = null)
            => Chosen(enumShape, toSeq(Enum.GetValues<TEnum>()).Choose(static item => Optional(Enum.GetName(item)).Map(name => (name, (object)item))));

        public override object? VisitOptional<TOptional, TElement>(IOptionalTypeShape<TOptional, TElement> optionalShape, object? state = null)
            => new Optioned<TOptional, TElement>(optionalShape.GetNoneConstructor(), optionalShape.GetSomeConstructor())
                .Shaped(optionalShape, Of(optionalShape.ElementType));

        public override object? VisitEnumerable<TEnumerable, TElement>(IEnumerableTypeShape<TEnumerable, TElement> enumerableShape, object? state = null)
            => new Sequence(Of(enumerableShape.ElementType)) {
                Source = enumerableShape,
                Set = enumerableShape.IsSetType,
                Collected = new CollectionForm<TEnumerable, TElement>(enumerableShape),
            };

        public override object? VisitDictionary<TDictionary, TKey, TValue>(IDictionaryTypeShape<TDictionary, TKey, TValue> dictionaryShape, object? state = null)
            => new Mapping(Of(dictionaryShape.KeyType), Of(dictionaryShape.ValueType)) {
                Source = dictionaryShape,
                Indexed = new DictionaryForm<TDictionary, TKey, TValue>(dictionaryShape),
            };

        public override object? VisitSurrogate<T, TSurrogate>(ISurrogateTypeShape<T, TSurrogate> surrogateShape, object? state = null)
            => Of(surrogateShape.SurrogateType) with { Source = surrogateShape };

        public override object? VisitUnion<TUnion>(IUnionTypeShape<TUnion> unionShape, object? state = null) {
            Marshaling marshaling = new Marshaling<TUnion>(unionShape.GetGetUnionCaseIndex(), toSeq(unionShape.UnionCases).Choose(held => Optional(held.Accept(this) as UnionCase<TUnion>)).Strict());
            Cases cased = Cased(unionShape, toSeq(unionShape.UnionCases).Map(static held => Of(held.UnionCaseType)), Some(marshaling));
            return unionShape.BaseType switch {
                IObjectTypeShape<TUnion> baseShape => Attached(cased, Looked(baseShape)),
                _ => cased,
            };
        }

        public override object? VisitUnionCase<TUnionCase, TUnion>(IUnionCaseShape<TUnionCase, TUnion> unionCaseShape, object? state = null)
            => new UnionCase<TUnion, TUnionCase>(unionCaseShape.Marshaler);

        public override object? VisitFunction<TFunction, TArgumentState, TResult>(IFunctionTypeShape<TFunction, TArgumentState, TResult> functionShape, object? state = null)
            => new Value(None) { Source = functionShape };

        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null)
            => new Seen<TDeclaringType, TPropertyType>(new Key.Named(propertyShape.Name), propertyShape.Name, propertyShape.AttributeProvider, propertyShape);

        public override object? VisitConstructor<TDeclaringType, TArgumentState>(IConstructorShape<TDeclaringType, TArgumentState> constructorShape, object? state = null) {
            if (constructorShape.Parameters.Count is 0) return constructorShape.GetDefaultConstructor();
            Constructor<TArgumentState, TDeclaringType> construct = constructorShape.GetParameterizedConstructor();
            return new Making<TDeclaringType, TArgumentState>(
                Arguments<TArgumentState>(constructorShape.Parameters, state),
                constructorShape.GetArgumentStateConstructor(),
                args => {
                    try {
                        return Try.lift(() => construct(ref args)).Run();
                    } finally {
                        args.Return();
                    }
                });
        }

        public override object? VisitMethod<TDeclaringType, TArgumentState, TResult>(IMethodShape<TDeclaringType, TArgumentState, TResult> methodShape, object? state = null) {
            if (!methodShape.IsStatic || typeof(TResult) != typeof(Fin<TDeclaringType>)) return null;
            MethodInvoker<TDeclaringType?, TArgumentState, TResult> invoke = methodShape.GetMethodInvoker();
            return new Making<TDeclaringType, TArgumentState>(
                Arguments<TArgumentState>(methodShape.Parameters, state),
                methodShape.GetArgumentStateConstructor(),
                args => Ran(invoke, args));
        }

        public override object? VisitParameter<TArgumentState, TParameterType>(IParameterShape<TArgumentState, TParameterType> parameterShape, object? state = null)
            => new Argument<TArgumentState, TParameterType>(
                state is Func<string, Key> keyed ? keyed(parameterShape.Name) : new Key.Named(parameterShape.Name),
                parameterShape.Name,
                parameterShape.Kind,
                parameterShape.AttributeProvider,
                parameterShape,
                parameterShape.HasDefaultValue ? Optional(parameterShape.DefaultValue) : None);

        private Seq<Argument<TArgumentState>> Arguments<TArgumentState>(IReadOnlyList<IParameterShape> parameters, object? state)
            => toSeq(parameters).Choose(parameter => Optional(parameter.Accept(this, state) as Argument<TArgumentState>)).Strict();

        private Facts<T> Looked<T>(IObjectTypeShape<T> shape) {
            Seq<Seen<T>> seen = toSeq(shape.Properties)
                .Filter(static property => property is { HasGetter: true, IsGetterPublic: true })
                .Choose(property => Optional(property.Accept(this) as Seen<T>))
                .Strict();
            FrozenDictionary<string, Key> keys = seen.AsEnumerable().DistinctBy(static held => held.Name, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static held => held.Name, static held => held.Key, StringComparer.OrdinalIgnoreCase);
            Func<string, Key> keyed = name => keys.TryGetValue(name, out Key? key) ? key : new Key.Named(name);
            Seq<Making<T>> factories = toSeq(toSeq(shape.Methods).Choose(method => Optional(method.Accept(this, keyed) as Making<T>)).OrderByDescending(static make => make.Arguments.Count));
            object? constructor = shape.Constructor?.Accept(this, keyed);
            Option<Making<T>> constructed = Optional(constructor as Making<T>);
            Option<Func<T>> parameterless = Optional(constructor as Func<T>);
            Seq<Making<T>> makers = factories + constructed.ToSeq();
            ILookup<Key, Argument> related = makers.Bind(static make => make.Arguments).ToLookup(static argument => argument.Key);
            Option<Making<T>> recorded = constructed.Filter(make => !make.Arguments.IsEmpty && make.Arguments.ForAll(argument => seen.Exists(held => held.Key == argument.Key)));
            Func<Option<T>> seed = () => Seeds<T>.Default()
                || makers.Choose(static make => make.Defaulted().ToOption()).Head
                || parameterless.Bind(static create => Try.lift(create).Run().ToOption());
            Lazy<Option<T>> defaults = new(seed);
            HashMap<Key, Lazy<StateMember>> members = toHashMap(seen.Map(held =>
                (held.Key, new Lazy<StateMember>(() => held.Member(recorded || factories.Head, seen, () => defaults.Value, toSeq(related[held.Key]))))));
            return new Facts<T>(seen, factories, recorded, key => members.Find(key).Map(static held => held.Value), () => seed().Bind(static held => Optional<object>(held)));
        }

        private static StateShape Membered<T>(IObjectTypeShape<T> shape, Facts<T> facts)
            => facts.Recorded.Match<StateShape>(
                Some: make => new Record(facts.Seen.Choose(held => facts.Member(held.Key))) {
                    Source = shape,
                    Make = Some<Making>(make.Joined(facts.Member)),
                    Seeded = facts.Seeded,
                    Lead = Stated<DefaultPropertyAttribute>([shape.Type]).Bind(static held => Optional(held.Name)).Bind(name => facts.Member(new Key.Named(name))),
                },
                None: () => new Value(Type.GetTypeCode(typeof(T)) switch {
                    >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Dimension,
                    >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Dimension,
                    _ => Option<Dimension>.None,
                }) {
                    Source = shape,
                    Members = facts.Factories.Head
                        .Map(make => make.Arguments.Choose(argument => facts.Seen.Find(held => held.Key == argument.Key && held.Fits(argument)).Bind(held => facts.Member(held.Key))))
                        .IfNone([]),
                    Make = facts.Factories.Head.Map(Making (make) => make.Joined(facts.Member)),
                    Seeded = facts.Seeded,
                });

        private static Choice Chosen(ITypeShape shape, Seq<(string Identifier, object Item)> items)
            => new(items.Map(item => (Titled(Optional<ICustomAttributeProvider>(shape.Type.GetField(item.Identifier)).ToSeq(), item.Identifier), item.Identifier, item.Item))) { Source = shape };

        private static Seq<Type> Closed(Type type)
            => toSeq(type.GetCustomAttributesData())
                .Filter(static held => string.Equals(held.AttributeType.FullName, typeof(IsClosedTypeAttribute).FullName, StringComparison.Ordinal))
                .Bind(static held => toSeq(held.NamedArguments))
                .Filter(static argument => string.Equals(argument.MemberName, nameof(IsClosedTypeAttribute.DerivedTypes), StringComparison.Ordinal))
                .Bind(static argument => argument.TypedValue.Value is IEnumerable<CustomAttributeTypedArgument> cases ? toSeq(cases) : [])
                .Choose(static entry => entry.Value is Type derived ? Some(derived) : None)
                .Map(derived => derived.IsGenericTypeDefinition ? derived.MakeGenericType(type.GetGenericArguments()) : derived)
                .Strict();

        private static Cases Cased(ITypeShape shape, Seq<StateShape> cases, Option<Marshaling> marshaling) {
            Cases made = new(cases.Map(static held => (Titled([held.Type], held.Type.Name), held))) { Source = shape, Marshaling = marshaling };
            return made with { Instances = made.Variants.Choose((index, held) => held.Shape.Seeded().Bind(payload => made.Marshal(index, payload))) };
        }

        private static StateShape Attached<T>(StateShape shape, Facts<T> facts)
            => shape with {
                Member = facts.Member,
                Factories = facts.Factories.Map(static Making (make) => make),
                Key = Optional(MetadataLookup.FindMetadataForConversion(typeof(T), static _ => true, static _ => true)).Map(static held => Of(held.KeyType)),
            };

        private static Fin<TDeclaringType> Ran<TDeclaringType, TArgumentState, TResult>(MethodInvoker<TDeclaringType?, TArgumentState, TResult> invoke, TArgumentState args)
            where TArgumentState : IArgumentState {
            TDeclaringType? target = default;
            try {
                return Try.lift(() => invoke(ref target, ref args)).Run().Bind(static called => called switch {
                    { IsCompletedSuccessfully: true, Result: Fin<TDeclaringType> result } => result,
                    _ => Fault.Of(UIReason.Derived, typeof(TResult)),
                });
            } finally {
                args.Return();
            }
        }
    }

    private sealed record Facts<T>(Seq<Seen<T>> Seen, Seq<Making<T>> Factories, Option<Making<T>> Recorded, Func<Key, Option<StateMember>> Member, Func<Option<object>> Seeded);

    private sealed record Optioning<TOptional>(ITypeShape Shape) : IShapeReader<StateShape> {
        public StateShape Read<TElement>() where TElement : notnull
            => new Optioned<TOptional, TElement>(
                    static () => Converted<Option<TElement>, TOptional>(Option<TElement>.None),
                    static held => Converted<Option<TElement>, TOptional>(Some(held)))
                .Shaped(Shape, Of<TElement>());

        private static TTarget Converted<TFrom, TTarget>(TFrom value) => value is TTarget held ? held : Fault.Of(UIReason.Derived, typeof(TTarget)).Throw<TTarget>();
    }
}

public abstract record StateMember(Key Key, string Name, StateShape Shape) {
    public Option<string> Help { get; init; }
    public bool Identifies { get; init; }
    internal Option<(double Low, double High)> Range { get; init; }

    public abstract bool Settable { get; }

    public abstract Type Owner { get; }

    public abstract Option<object> Fallback { get; }

    public abstract Option<object> Held(object owner);
}

public abstract record StateMember<TOwner>(Key Key, string Name, StateShape Shape) : StateMember(Key, Name, Shape) where TOwner : notnull {
    public sealed override Type Owner => typeof(TOwner);

    public abstract TResult Read<TResult>(IMemberReader<TOwner, TResult> reader);

    internal abstract Fin<TOwner> Written(TOwner owner, object value);
}

public sealed record StateMember<TOwner, T>(Key Key, string Name, StateShape Shape) : StateMember<TOwner>(Key, Name, Shape) where TOwner : notnull where T : notnull {
    public Func<TOwner, Option<T>> Get { get; init; } = static _ => None;
    public Option<Func<TOwner, T, Fin<TOwner>>> Set { get; init; }
    public Option<T> Default { get; init; }

    public override bool Settable => Set.IsSome;

    public override Option<object> Fallback => Default.Map(static object (held) => held);

    public override Option<object> Held(object owner) => owner is TOwner typed ? Get(typed).Map(static object (held) => held) : None;

    public override TResult Read<TResult>(IMemberReader<TOwner, TResult> reader) => reader.Read(this);

    internal override Fin<TOwner> Written(TOwner owner, object value)
        => from set in Set.ToFin(Fault.Of(UIReason.Derived, Key))
           from held in value is T typed ? Fin.Succ(typed) : Fault.Of(UIReason.Unfit, Name)
           from made in set(owner, held)
           select made;
}

// --- [CONSTRUCTION] --------------------------------------------------------------------

internal abstract record Argument(Key Key, string Name, ParameterKind Kind, ICustomAttributeProvider Attributes, ITypeShape Parameter) {
    internal abstract Option<TValue> Fallback<TValue>();

    internal abstract StateMember Synthetic<TOwner>();
}

internal abstract record Argument<TArgumentState>(Key Key, string Name, ParameterKind Kind, ICustomAttributeProvider Attributes, ITypeShape Parameter)
    : Argument(Key, Name, Kind, Attributes, Parameter) {
    internal abstract Fin<TArgumentState> Given<TOwner>(TArgumentState args, StateMember member, Option<object> value);

    internal abstract Fin<TArgumentState> Copied<TOwner>(TArgumentState args, TOwner owner, Seq<Seen<TOwner>> seen);

    internal abstract Fin<TArgumentState> Put<TValue>(TArgumentState args, TValue value);

    internal abstract Fin<TArgumentState> Defaulted(TArgumentState args);
}

internal sealed record Argument<TArgumentState, TParameterType>(
    Key Key, string Name, ParameterKind Kind, ICustomAttributeProvider Attributes, IParameterShape<TArgumentState, TParameterType> Shape, Option<TParameterType> Default)
    : Argument<TArgumentState>(Key, Name, Kind, Attributes, Shape.ParameterType) {
    internal override Fin<TArgumentState> Given<TOwner>(TArgumentState args, StateMember member, Option<object> value)
        => value.Match(
            Some: held => Lifted(held).Map(typed => Assigned(args, typed)).ToFin(Fault.Of(UIReason.Unfit, Key)),
            None: () => Filled(args, Oblivious.Defaulted<TOwner, TParameterType>(member) || Default || Emptied()));

    internal override Fin<TArgumentState> Copied<TOwner>(TArgumentState args, TOwner owner, Seq<Seen<TOwner>> seen)
        => seen.Find(held => held.Key == Key).Bind(static held => held is Seen<TOwner, TParameterType> typed ? Some(typed) : None)
            .Map(typed => Assigned(args, typed.Get(owner)))
            .ToFin(Fault.Of(UIReason.Missing, Key));

    internal override Fin<TArgumentState> Put<TValue>(TArgumentState args, TValue value) => value is TParameterType typed ? Assigned(args, typed) : Fault.Of(UIReason.Unfit, Key);

    internal override Fin<TArgumentState> Defaulted(TArgumentState args) => Filled(args, Default || Emptied());

    internal override Option<TValue> Fallback<TValue>() => Default.Bind(static held => held is TValue typed ? Some(typed) : None);

    internal override StateMember Synthetic<TOwner>() => Oblivious.Synthetic<TOwner, TParameterType>(Key, Name, Attributes, Shape.ParameterType, Default);

    private Option<TParameterType> Lifted(object value)
        => value is TParameterType typed
            ? Some(typed)
            : StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Optional: var optional } ? optional.Bind(open => open is Optioned<TParameterType> held ? held.Lifted(value) : None) : None;

    private Option<TParameterType> Emptied()
        => StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Optional: var optional } ? optional.Bind(static open => open is Optioned<TParameterType> held ? Some(held.Empty) : None) : None;

    private Fin<TArgumentState> Filled(TArgumentState args, Option<TParameterType> fallback)
        => fallback.Match(
            Some: held => Fin.Succ(Assigned(args, held)),
            None: () => Kind switch {
                ParameterKind.MemberInitializer => args,
                ParameterKind.MethodParameter => Fault.Of(UIReason.Missing, Key),
            });

    private TArgumentState Assigned(TArgumentState args, TParameterType value) {
        Shape.GetSetter()(ref args, value);
        return args;
    }
}

internal abstract record Making(Seq<Argument> Arguments) {
    internal Seq<StateMember> Parameters { get; init; }
}

internal abstract record Making<T>(Seq<Argument> Arguments) : Making(Arguments) {
    internal abstract Fin<T> Built(Func<StateMember, Option<object>> given);

    internal abstract Fin<T> Rebuilt<TValue>(T owner, Key key, TValue value, Seq<Seen<T>> seen);

    internal abstract Fin<T> Defaulted();

    internal abstract Fin<T> Made<TValue>(TValue value);

    internal Making<T> Joined(Func<Key, Option<StateMember>> member) => this with { Parameters = Arguments.Map(argument => member(argument.Key).IfNone(argument.Synthetic<T>)) };
}

internal sealed record Making<T, TArgumentState>(Seq<Argument<TArgumentState>> Typed, Func<TArgumentState> Start, Func<TArgumentState, Fin<T>> Finish)
    : Making<T>(Typed.Map(static Argument (held) => held)) where TArgumentState : IArgumentState {
    internal override Fin<T> Built(Func<StateMember, Option<object>> given)
        => Applied(Parameters.Zip(Typed), (args, row) => row.Second.Given<T>(args, row.First, given(row.First)));

    internal override Fin<T> Rebuilt<TValue>(T owner, Key key, TValue value, Seq<Seen<T>> seen)
        => Applied(Typed, (args, argument) => argument.Key == key ? argument.Put(args, value) : argument.Copied(args, owner, seen));

    internal override Fin<T> Defaulted() => Applied(Typed, static (args, argument) => argument.Defaulted(args));

    internal override Fin<T> Made<TValue>(TValue value) => Applied(Typed, (args, argument) => argument.Put(args, value));

    private Fin<T> Applied<TItem>(Seq<TItem> items, Func<TArgumentState, TItem, Fin<TArgumentState>> assign) {
        TArgumentState state = Start();
        return Try.lift<TArgumentState>(() => items.FoldM(state, (args, item) => assign(args, item)).As()).Run().Match<Fin<T>>(
            Succ: Finish,
            Fail: error => {
                state.Return();
                return error;
            });
    }
}

internal abstract record Seen<TOwner>(Key Key, string Name, ICustomAttributeProvider Attributes) {
    internal abstract StateMember Member(Option<Making<TOwner>> make, Seq<Seen<TOwner>> seen, Func<Option<TOwner>> seed, Seq<Argument> related);

    internal abstract bool Fits(Argument argument);
}

internal sealed record Seen<TOwner, T>(Key Key, string Name, ICustomAttributeProvider Attributes, IPropertyShape<TOwner, T> Shape) : Seen<TOwner>(Key, Name, Attributes) {
    private readonly Getter<TOwner, T> _get = Shape.GetGetter();

    internal T Get(TOwner owner) => _get(ref owner);

    internal override StateMember Member(Option<Making<TOwner>> make, Seq<Seen<TOwner>> seen, Func<Option<TOwner>> seed, Seq<Argument> related)
        => Oblivious.Member(this, make, seen, seed, related);

    internal override bool Fits(Argument argument) => argument.Parameter.Type.IsAssignableFrom(typeof(T));

    internal Option<Func<TOwner, T, Fin<TOwner>>> Written(Option<Making<TOwner>> make, Seq<Seen<TOwner>> seen)
        => (from copy in Copies<TOwner>.Copy
            from assign in Accessor
            select new Func<TOwner, T, Fin<TOwner>>((owner, value) => copy(owner).ToFin(Fault.Of(UIReason.Derived, Key)).Bind(held => Try.lift(() => Assigned(assign, held, value)).Run())))
            || make.Filter(held => held.Arguments.Exists(argument => argument.Key == Key)).Map(held => new Func<TOwner, T, Fin<TOwner>>((owner, value) => held.Rebuilt(owner, Key, value, seen)));

    private Option<Setter<TOwner, T>> Accessor
        => Shape switch {
            { HasSetter: true, IsSetterPublic: true } => Shape.GetSetter(),
            { MemberInfo: PropertyInfo { SetMethod: { IsPublic: true } method } }
                => typeof(TOwner).IsValueType ? method.CreateDelegate<Setter<TOwner, T>>() : Initialized(method.CreateDelegate<Action<TOwner, T>>()),
            _ => None,
        };

    private static Setter<TOwner, T> Initialized(Action<TOwner, T> assign) => (ref owner, value) => assign(owner, value);

    private static TOwner Assigned(Setter<TOwner, T> assign, TOwner owner, T value) {
        assign(ref owner, value);
        return owner;
    }
}

public abstract record Collected {
    private protected Collected() { }
}

public sealed record CollectionForm<TEnumerable, TElement> : Collected {
    private readonly IEnumerableTypeShape<TEnumerable, TElement> _shape;

    internal CollectionForm(IEnumerableTypeShape<TEnumerable, TElement> shape) => _shape = shape;

    public Seq<TElement> Items(TEnumerable held) => toSeq(_shape.GetGetEnumerable()(held));

    public Option<Func<Seq<TElement>, TEnumerable>> Made
        => _shape.ConstructionStrategy switch {
            CollectionConstructionStrategy.Parameterized => Some<Func<Seq<TElement>, TEnumerable>>(items => _shape.GetParameterizedConstructor()(items.AsSpan())),
            CollectionConstructionStrategy.Mutable => Some<Func<Seq<TElement>, TEnumerable>>(items => items.Fold(_shape.GetDefaultConstructor()(), (made, item) => Appended(_shape.GetAppender(), made, item))),
            CollectionConstructionStrategy.None => None,
        };

    private static TEnumerable Appended(EnumerableAppender<TEnumerable, TElement> append, TEnumerable made, TElement item) {
        append(ref made, item);
        return made;
    }
}

internal abstract record Marshaling {
    internal abstract Option<(int Index, object Payload)> Unmarshal(object value);

    internal abstract Option<object> Marshal(int index, object payload);
}

internal sealed record Marshaling<TUnion>(Getter<TUnion, int> Index, Seq<UnionCase<TUnion>> Cases) : Marshaling {
    internal override Option<(int Index, object Payload)> Unmarshal(object value)
        => value switch {
            TUnion union => from at in Try.lift(() => Index(ref union)).Run().ToOption()
                            from payload in Cases.At(at).Bind(held => held.Unmarshal(union))
                            select (at, payload),
            _ => None,
        };

    internal override Option<object> Marshal(int index, object payload) => Cases.At(index).Bind(held => held.Marshal(payload));
}

internal abstract record UnionCase<TUnion> {
    internal abstract Option<object> Marshal(object payload);

    internal abstract Option<object> Unmarshal(TUnion union);
}

internal sealed record UnionCase<TUnion, TUnionCase>(IMarshaler<TUnionCase, TUnion> Marshaler) : UnionCase<TUnion> {
    internal override Option<object> Marshal(object payload) => payload is TUnionCase held ? Optional<object>(Marshaler.Marshal(held)) : None;

    internal override Option<object> Unmarshal(TUnion union) => Optional<object>(Marshaler.Unmarshal(union));
}

public abstract record Indexed {
    private protected Indexed() { }

    public abstract Fin<Seq<(object Key, object Value)>> ToEntries(object dictionary);

    public abstract Fin<object> FromEntries(Seq<(object Key, object Value)> entries);
}

public sealed record DictionaryForm<TDictionary, TKey, TValue> : Indexed where TKey : notnull {
    private readonly IDictionaryTypeShape<TDictionary, TKey, TValue> _shape;

    internal DictionaryForm(IDictionaryTypeShape<TDictionary, TKey, TValue> shape) => _shape = shape;

    public Seq<KeyValuePair<TKey, TValue>> Pairs(TDictionary held) => toSeq(_shape.GetGetDictionary()(held));

    public Option<TValue> Find(TDictionary held, TKey key) => _shape.GetGetDictionary()(held).TryGetValue(key, out TValue? found) ? Optional(found) : None;

    public Option<Func<Seq<KeyValuePair<TKey, TValue>>, TDictionary>> Made
        => _shape.ConstructionStrategy switch {
            CollectionConstructionStrategy.Parameterized => Some<Func<Seq<KeyValuePair<TKey, TValue>>, TDictionary>>(pairs => _shape.GetParameterizedConstructor()(pairs.AsSpan())),
            CollectionConstructionStrategy.Mutable => Some<Func<Seq<KeyValuePair<TKey, TValue>>, TDictionary>>(pairs =>
                pairs.Fold(_shape.GetDefaultConstructor()(), (made, pair) => Inserted(_shape.GetInserter(DictionaryInsertionMode.Overwrite), made, pair))),
            CollectionConstructionStrategy.None => None,
        };

    public Option<Func<TDictionary, TKey, TValue, TDictionary>> Put
        => Made.Map<Func<TDictionary, TKey, TValue, TDictionary>>(make => (held, key, value) =>
            make(Pairs(held).Filter(pair => !EqualityComparer<TKey>.Default.Equals(pair.Key, key)).Add(KeyValuePair.Create(key, value))));

    public override Fin<Seq<(object Key, object Value)>> ToEntries(object dictionary)
        => dictionary is TDictionary held ? Pairs(held).Map(static pair => ((object)pair.Key, (object)pair.Value!)) : Fault.Of(UIReason.Unfit, (dictionary.GetType(), typeof(TDictionary)));

    public override Fin<object> FromEntries(Seq<(object Key, object Value)> entries)
        => from make in Made.ToFin(Fault.Of(UIReason.Missing, typeof(TDictionary)))
           from pairs in entries
               .Traverse(static entry => entry is (TKey key, TValue value) ? Fin.Succ(KeyValuePair.Create(key, value)) : Fault.Of(UIReason.Unfit, (entry.Key.GetType(), entry.Value.GetType(), typeof(TDictionary))))
               .As()
           select (object)make(pairs)!;

    private static TDictionary Inserted(DictionaryInserter<TDictionary, TKey, TValue> insert, TDictionary made, KeyValuePair<TKey, TValue> pair) {
        insert(ref made, pair.Key, pair.Value);
        return made;
    }
}

internal abstract record Optioned;

internal abstract record Optioned<TOptional> : Optioned {
    internal abstract TOptional Empty { get; }

    internal abstract Option<TOptional> Lifted(object value);
}

internal sealed record Optioned<TOptional, TElement>(Func<TOptional> Absent, Func<TElement, TOptional> Present) : Optioned<TOptional> {
    internal override TOptional Empty => Absent();

    internal override Option<TOptional> Lifted(object value) => value is TElement held ? Some(Present(held)) : None;

    internal StateShape Shaped(ITypeShape shape, StateShape inner)
        => new StateShape.Maybe(inner) { Source = shape, Instance = inner.Seeded(), Optional = Some<Optioned>(this), Seeded = () => Optional<object>(Empty) };
}

public sealed record KeyForm<T, TKey>(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) where T : notnull where TKey : notnull;

internal static class Keying<T, TKey> where T : notnull where TKey : notnull {
    internal static Option<KeyForm<T, TKey>> Form { get; } = Optional(MetadataLookup.Find(typeof(T))).Bind(static metadata => metadata.Switch(
        keyedValueObject: static held => Keyed(held, held.TryGetFromKey, held.ConvertFromKey),
        keyedSmartEnum: static held => Keyed(held, held.TryGetFromKey, held.ConvertFromKey),
        adHocUnion: static _ => Factored(),
        complexValueObject: static _ => Factored(),
        keylessSmartEnum: static _ => Option<KeyForm<T, TKey>>.None,
        regularUnion: static _ => Factored())) || Factored();

    private static Option<KeyForm<T, TKey>> Keyed(Metadata.Keyed held, TryGetFromKey? valid, Delegate? make)
        => held.ConvertToKey is Func<T, TKey> read
            ? Some(new KeyForm<T, TKey>(read, key => (valid, make) switch {
                ( { } check, _) => Checked(check, key),
                (null, Func<TKey, T> convert) => Try.lift(() => convert(key)).Run().MapFail(failure => Fault.Of(UIReason.Unreadable, key, inner: failure)),
                (null, _) => Fault.Of(UIReason.Derived, typeof(T)),
            }))
            : None;

    private static Fin<T> Checked(TryGetFromKey check, TKey key)
        => (check(key, out object? made, out object? error), made) switch {
            (true, T typed) => typed,
            _ => Fault.Of(UIReason.Unreadable, (key, error)),
        };

    private static Option<KeyForm<T, TKey>> Factored()
        => Optional(MetadataLookup.FindMetadataForConversion(
                typeof(T),
                static factory => factory.ValueType == typeof(TKey) && factory.UseForSerialization.HasFlag(SerializationFrameworks.SystemTextJson),
                static _ => false))
            .Filter(static _ => typeof(T).IsAssignableTo(typeof(IConvertible<TKey>)))
            .Map(static _ => new KeyForm<T, TKey>(
                static value => ((IConvertible<TKey>)value).ToValue(),
                static key => Try.lift(() => Optional(System.Text.Json.JsonSerializer.Deserialize<T>(System.Text.Json.JsonSerializer.SerializeToElement(key)))).Run()
                    .Bind(static made => made.ToFin(Fault.Of(UIReason.Missing, typeof(T))))
                    .MapFail(failure => Fault.Of(UIReason.Unreadable, key, inner: failure))));
}

internal static class Copies<T> {
    internal static Option<Func<T, Option<T>>> Copy { get; } = typeof(T).IsValueType
        ? Some<Func<T, Option<T>>>(static held => Some(held))
        : Optional(typeof(T).GetMethod("<Clone>$", Type.EmptyTypes))
            .Map(static clone => clone.CreateDelegate<Func<T, object>>())
            .Map<Func<T, Option<T>>>(static clone => held => clone(held) is T copy ? Some(copy) : None);
}

internal static class Seeds<T> {
    internal static Func<Option<T>> Default { get; } = Optional(typeof(T).GetProperty(nameof(Default), BindingFlags.Public | BindingFlags.Static))
        .Filter(static held => held.PropertyType == typeof(T))
        .Bind(static held => Optional(held.GetMethod))
        .Map(static getter => getter.CreateDelegate<Func<T>>())
        .Map<Func<Option<T>>>(static read => () => Optional(read()))
        .IfNone(static () => static () => None);
}

// --- [OPENINGS] ------------------------------------------------------------------------

#nullable disable
file sealed record Opening<TResult>(IShapeReader<TResult> Reader) : ITypeShapeFunc {
    public object Invoke<T>(ITypeShape<T> typeShape, object state = null) => Reader.Read<T>();
}

file static class Oblivious {
    internal static StateMember Member<TOwner, T>(Seen<TOwner, T> seen, Option<Making<TOwner>> make, Seq<Seen<TOwner>> all, Func<Option<TOwner>> seed, Seq<Argument> related) {
        Seq<ICustomAttributeProvider> sources = [seen.Attributes, .. related.Map(static argument => argument.Attributes)];
        return new StateMember<TOwner, T>(seen.Key, StateShape.Titled(sources, seen.Name), StateShape.Of(seen.Shape.PropertyType)) {
            Help = StateShape.Stated<DescriptionAttribute>(sources).Map(static held => held.Description),
            Range = StateShape.Stated<RangeAttribute>(sources).Map(static held => (Convert.ToDouble(held.Minimum, CultureInfo.InvariantCulture), Convert.ToDouble(held.Maximum, CultureInfo.InvariantCulture))),
            Get = owner => Optional(seen.Get(owner)),
            Set = seen.Written(make, all),
            Default = seed().Bind(owner => Optional(seen.Get(owner))) || related.Choose(static argument => argument.Fallback<T>()).Head,
            Identifies = StateShape.Stated<KeyAttribute>(sources).IsSome,
        };
    }

    internal static StateMember Synthetic<TOwner, T>(Key key, string name, ICustomAttributeProvider attributes, ITypeShape<T> typed, Option<T> fallback)
        => new StateMember<TOwner, T>(key, StateShape.Titled([attributes], name), StateShape.Of(typed)) { Default = fallback };

    internal static Option<T> Defaulted<TOwner, T>(StateMember member) => member is StateMember<TOwner, T> typed ? typed.Default : None;
}
#nullable restore
