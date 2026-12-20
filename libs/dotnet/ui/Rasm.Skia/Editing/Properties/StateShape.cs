using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Mounting;
using Wacton.Unicolour;

namespace Rasm.Skia.Editing.Properties;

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

    private static readonly ConditionalWeakTable<Type, Lazy<StateShape>> s_shapes = [];
    private static readonly Shaping s_shaping = new();

    public required ITypeShape Source { get; init; }
    internal Option<Making> Make { get; init; }
    internal Func<Option<object>> Seeded { get; init; } = static () => None;
    internal Func<Key, Option<StateMember>> Member { get; init; } = static _ => None;
    internal Seq<Making> Factories { get; init; }
    public Option<StateShape> Key { get; init; }

    public Type Type => Source.Type;

    public sealed override string ToString() => Type.Name;

    public static StateShape Of<T>() where T : notnull => Shaped(typeof(T), static () => s_shaping.Visit<T>());

    public static StateShape Of(Type type) => Shaped(type, () => Resolved(type).Invoke(s_shaping));

    internal static StateShape Of(ITypeShape shape) => Shaped(shape.Type, () => shape.Invoke(s_shaping));

    private static ITypeShape Resolved(Type type)
        => Shaping.GeneratedTypeShapeProvider.GetTypeShape(type) ?? ReflectionTypeShapeProvider.Default.GetTypeShape(type);

    private static StateShape Shaped(Type type, Func<object?> build)
        => s_shapes.GetOrAdd(type, static (_, made) => new Lazy<StateShape>(() => made() switch {
            StateShape shape => shape,
            var other => Fault.Of(SkiaReason.Derived, other).Throw<StateShape>(),
        }), build).Value;

    public TResult Read<TResult>(IShapeReader<TResult> reader)
        => Source.Invoke(new Opening<TResult>(reader)) is TResult result ? result : Fault.Of(SkiaReason.Derived, (Type, typeof(TResult))).Throw<TResult>();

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

    internal static Option<TAttribute> Stated<TAttribute>(Seq<IGenericCustomAttributeProvider> sources) where TAttribute : Attribute
        => sources.Choose(static source => Optional(source.GetCustomAttribute<TAttribute>(inherit: true))).Head;

    internal static string Titled(Seq<IGenericCustomAttributeProvider> sources, string name)
        => Stated<DisplayAttribute>(sources).Bind(static held => Optional(held.GetName())).IfNone(() => Worded(name));

    // --- [CONSTRUCTION]

    public Seq<StateMember> Stored
        => this switch {
            Record { Members: var members } => members.Filter(static member => member.Settable),
            Value { Members: var members } => members.Filter(static member => member.Settable),
            Choice or Cases or Sequence or Mapping or Maybe => [],
        };

    public Seq<StateMember> Parameters => Make.Map(static make => make.Parameters).IfNone([]);

    public static Option<(Func<T, Seq<TElement>> Items, Option<Func<Seq<TElement>, T>> Made)> Collection<T, TElement>(
        CollectionConstructionOptions<TElement> options = default) where T : notnull
        => Of<T>() is Sequence { Source: IEnumerableTypeShape<T, TElement> shape }
            ? Some<(Func<T, Seq<TElement>> Items, Option<Func<Seq<TElement>, T>> Made)>((held => toSeq(shape.GetGetEnumerable()(held)), shape.ConstructionStrategy switch {
                CollectionConstructionStrategy.Parameterized => Some<Func<Seq<TElement>, T>>(items => shape.GetParameterizedConstructor()(items.AsSpan(), in options)),
                CollectionConstructionStrategy.Mutable => Some<Func<Seq<TElement>, T>>(items => {
                    EnumerableAppender<T, TElement> append = shape.GetAppender();
                    return items.Fold(shape.GetDefaultConstructor()(in options), (held, item) => {
                        append(ref held, item);
                        return held;
                    });
                }),
                CollectionConstructionStrategy.None => None,
            }))
            : None;

    public static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> Keys<T, TKey>() where T : notnull where TKey : notnull => Keys<T, TKey>(CultureInfo.InvariantCulture);

    public static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> Keys<T, TKey>(IFormatProvider? provider) where T : notnull where TKey : notnull
        => Keying<T, TKey>.For(provider);

    internal static Option<Type> KeyedType(Type type)
        => IsSmartEnumType(type)
            ? None
            : toSeq(type.GetInterfaces())
                .Find(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IKeyedObject<>))
                .Map(static iface => iface.GenericTypeArguments[0]);

    internal static bool IsSmartEnumType(Type type)
        => type.IsDefined(typeof(SmartEnumAttribute), inherit: false)
            || type.GetInterfaces().Any(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(ISmartEnum<>));

    public Option<Func<TKey, Fin<T>>> Factory<T, TKey>() where T : notnull
        => Factories.Choose(static make => make is Making<T> { Arguments: [{ Parameter.Type: var key }] } typed && key == typeof(TKey) ? Some(typed) : None)
            .Head
            .Map(static make => new Func<TKey, Fin<T>>(make.Made));

    public Fin<T> Built<T>(Func<StateMember, Option<object>> member) where T : notnull
        => from make in Make.Bind(static held => held is Making<T> typed ? Some(typed) : None).ToFin(Fault.Of(SkiaReason.Missing, Type))
           from made in make.Built(member)
           from whole in Stored
               .Filter(held => !make.Parameters.Exists(parameter => parameter.Key == held.Key))
               .Choose(held => member(held).Map(value => (Member: held, Value: value)))
               .FoldM(made, static (owner, row) => row.Member.Written(owner, row.Value))
               .As()
           select whole;

    // --- [CASES]

    public sealed record Value(Option<Notation> Notation) : StateShape {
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

    public sealed record Sequence : StateShape {
        private readonly ITypeShape _element;

        internal Sequence(ITypeShape element) => _element = element;

        public StateShape Element => Of(_element);

        public bool Set { get; init; }
    }

    public sealed record Mapping : StateShape {
        private readonly ITypeShape _index;
        private readonly ITypeShape _element;

        internal Mapping(ITypeShape index, ITypeShape element) => (_index, _element) = (index, element);

        public StateShape Index => Of(_index);
        public StateShape Element => Of(_element);

        public required Indexed Indexed { get; init; }
    }

    public sealed record Maybe : StateShape {
        private readonly ITypeShape _inner;
        private readonly Lazy<Option<object>> _instance;

        internal Maybe(ITypeShape inner) => (_inner, _instance) = (inner, new(() => Of(inner).Seeded()));

        public StateShape Inner => Of(_inner);
        public Option<object> Instance => _instance.Value;
        internal Option<Optioned> Optional { get; init; }
    }

    // --- [VISITOR]

    [GenerateShapeFor<ScaleCurve>(InferClosedTypePolymorphism = true)]
    [GenerateShapeFor<FrameSchedule>(InferClosedTypePolymorphism = true)]
    [GenerateShapeFor<Waits>]
    private sealed partial class Shaping : TypeShapeVisitor, ITypeShapeFunc {
        public object? Invoke<T>(ITypeShape<T> typeShape, object? state = null) => Visit(typeShape);

        internal object? Visit<T>(ITypeShape<T>? supplied = null)
            => (GeneratedTypeShapeProvider.GetTypeShape<T>() ?? TypeShapeResolver.ResolveDynamic<T>()
                ?? supplied ?? ReflectionTypeShapeProvider.Default.GetTypeShape<T>()).Accept(this);

        public override object? VisitObject<T>(IObjectTypeShape<T> objectShape, object? state = null) {
            Facts<T> facts = Looked(objectShape);
            return Attached(Recognized(objectShape)
                .IfNone(() => typeof(T) switch {
                    { IsConstructedGenericType: true } optional when optional.GetGenericTypeDefinition() == typeof(Option<>)
                        => Resolved(optional.GenericTypeArguments[0]).Invoke(new Optioning<T>(objectShape)) is Maybe maybe
                            ? maybe : Fault.Of(SkiaReason.Derived, optional).Throw<StateShape>(),
                    var length when length == typeof(UnitsNet.Length) => new Value(new Notation.Spatial()) { Source = objectShape },
                    var area when area == typeof(UnitsNet.Area) => new Value(new Notation.Spatial(2)) { Source = objectShape },
                    var volume when volume == typeof(UnitsNet.Volume) => new Value(new Notation.Spatial(3)) { Source = objectShape },
                    var quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                        => new Value(new Notation.Physical(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.UnitKey)) { Source = objectShape },
                    var day when day == typeof(NodaTime.LocalDate) => new Value(new Notation.Time(NodaTime.Duration.FromDays(1))) { Source = objectShape },
                    var time when time.Assembly == typeof(NodaTime.Duration).Assembly => new Value(new Notation.Time(NodaTime.Duration.FromSeconds(1))) { Source = objectShape },
                    var colour when colour.IsAssignableTo(typeof(Unicolour)) => new Value(None) { Source = objectShape },
                    _ when Closed(objectShape) is { IsEmpty: false } cases => Cased(objectShape, cases, None),
                    _ => Membered(objectShape, facts),
                }), facts);
        }

        private static Option<StateShape> Recognized<T>(IObjectTypeShape<T> objectShape)
            => SmartEnumItems(typeof(T)).Map(StateShape (rows) => Chosen(objectShape, rows))
                || KeyedType(typeof(T)).Filter(static key => key != typeof(T)).Map(key => Of(key) with { Source = objectShape })
                || (typeof(T).IsDefined(typeof(RegularUnionAttribute), inherit: false)
                    ? Some(RegularUnionVariants(typeof(T)).Map(Of).Strict()).Filter(static variants => !variants.IsEmpty)
                        .Map(StateShape (variants) => Cased(objectShape, variants, None))
                    : None);

        private static Option<Seq<(string Identifier, object Item)>> SmartEnumItems(Type type)
            => (type.GetInterfaces().Any(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(ISmartEnum<>))
                || type.IsDefined(typeof(SmartEnumAttribute), inherit: false))
                && type.GetProperty("Items", BindingFlags.Public | BindingFlags.Static)?.GetValue(null) is System.Collections.IEnumerable items
                ? SmartEnumFields(type, items)
                : None;

        private static Option<Seq<(string Identifier, object Item)>> SmartEnumFields(Type type, System.Collections.IEnumerable items) {
            Seq<(string Name, object Value)> fields = toSeq(type.GetFields(BindingFlags.Public | BindingFlags.Static))
                .Filter(field => field.FieldType == type)
                .Choose(static field => Optional(field.GetValue(null)).Map(value => (field.Name, value)))
                .Strict();
            return Some(toSeq(items.Cast<object>()).Map((item, index) => (
                fields.Find(field => Equals(field.Value, item)).Map(static field => field.Name)
                    .IfNone(() => index.ToString(CultureInfo.InvariantCulture)), item)).Strict()).Filter(static rows => !rows.IsEmpty);
        }

        private static Seq<Type> RegularUnionVariants(Type root) {
            static Seq<Type> Collect(Type owner, Type rootType)
                => toSeq(owner.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                    .Filter(nested => nested.IsAssignableTo(rootType))
                    .Bind(nested => nested.IsAbstract ? Collect(nested, rootType) : Seq(nested));
            return Collect(root, root);
        }

        public override object? VisitEnum<TEnum, TUnderlying>(IEnumTypeShape<TEnum, TUnderlying> enumShape, object? state = null)
            => Chosen(enumShape, toSeq(Enum.GetValues<TEnum>()).Choose(static item => Optional(Enum.GetName(item)).Map(name => (name, (object)item))));

        public override object? VisitOptional<TOptional, TElement>(IOptionalTypeShape<TOptional, TElement> optionalShape, object? state = null)
            => new Optioned<TOptional, TElement>(optionalShape.GetNoneConstructor(), optionalShape.GetSomeConstructor())
                .Shaped(optionalShape, optionalShape.ElementType);

        public override object? VisitEnumerable<TEnumerable, TElement>(IEnumerableTypeShape<TEnumerable, TElement> enumerableShape, object? state = null)
            => new Sequence(enumerableShape.ElementType) {
                Source = enumerableShape,
                Set = enumerableShape.IsSetType,
            };

        public override object? VisitDictionary<TDictionary, TKey, TValue>(IDictionaryTypeShape<TDictionary, TKey, TValue> dictionaryShape, object? state = null)
            => new Mapping(dictionaryShape.KeyType, dictionaryShape.ValueType) {
                Source = dictionaryShape,
                Indexed = new DictionaryForm<TDictionary, TKey, TValue>(dictionaryShape),
            };

        public override object? VisitSurrogate<T, TSurrogate>(ISurrogateTypeShape<T, TSurrogate> surrogateShape, object? state = null) {
            Option<StateShape> key = KeyOf<T>();
            return key.IfNone(() => Of(surrogateShape.SurrogateType)) with { Source = surrogateShape, Key = key };
        }

        public override object? VisitUnion<TUnion>(IUnionTypeShape<TUnion> unionShape, object? state = null) {
            Getter<TUnion, int> index = unionShape.GetGetUnionCaseIndex();
            Seq<(Func<object, Option<object>> Marshal, Func<TUnion, Option<object>> Unmarshal)> cases = toSeq(unionShape.UnionCases)
                .Choose(held => held.Accept(this) is ValueTuple<Func<object, Option<object>>, Func<TUnion, Option<object>>> pair ? Some(pair) : None).Strict();
            Marshaling marshaling = new((at, payload) => cases.At(at).Bind(held => held.Marshal(payload)),
                value => value is TUnion union
                    ? from at in Try.lift(() => index(ref union)).Run().ToOption()
                      from payload in cases.At(at).Bind(held => held.Unmarshal(union))
                      select (at, payload)
                    : None);
            Cases cased = Cased(unionShape, toSeq(unionShape.UnionCases).Map(static held => Of(held.UnionCaseType)), Some(marshaling));
            return unionShape.BaseType switch {
                IObjectTypeShape<TUnion> baseShape => Attached(cased, Looked(baseShape)),
                _ => cased,
            };
        }

        public override object? VisitUnionCase<TUnionCase, TUnion>(IUnionCaseShape<TUnionCase, TUnion> unionCaseShape, object? state = null) {
            IMarshaler<TUnionCase, TUnion> marshaler = unionCaseShape.Marshaler;
            return ValueTuple.Create<Func<object, Option<object>>, Func<TUnion, Option<object>>>(
                payload => payload is TUnionCase held ? Optional<object>(marshaler.Marshal(held)) : None,
                union => Optional<object>(marshaler.Unmarshal(union)));
        }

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

        public override object? VisitMethod<TDeclaringType, TArgumentState, TResult>(IMethodShape<TDeclaringType, TArgumentState, TResult> methodShape, object? state = null)
            => methodShape switch { { IsStatic: false } or { IsAsync: true } => null,
                { Parameters.Count: 0 } when typeof(TResult) == typeof(TDeclaringType)
                    => new Func<Option<TDeclaringType>>(() => Ran(methodShape.GetMethodInvoker(), methodShape.GetArgumentStateConstructor()()).ToOption()),
                _ when typeof(TResult) == typeof(Fin<TDeclaringType>) => new Making<TDeclaringType, TArgumentState>(
                    Arguments<TArgumentState>(methodShape.Parameters, state), methodShape.GetArgumentStateConstructor(), args => Ran(methodShape.GetMethodInvoker(), args)),
                _ => null,
            };

        public override object? VisitParameter<TArgumentState, TParameterType>(IParameterShape<TArgumentState, TParameterType> parameterShape, object? state = null)
            => new Argument<TArgumentState, TParameterType>(
                state is Func<string, Key> keyed ? keyed(parameterShape.Name) : new Key.Named(parameterShape.Name),
                parameterShape.Name,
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
            Seq<object> methods = toSeq(shape.Methods).Choose(method => Optional(method.Accept(this, keyed))).Strict();
            HashMap<Key, Seen<T>> readers = toHashMap(seen.Map(static member => (member.Key, member)));
            Seq<Making<T>> factories = toSeq(methods.OfType<Making<T>>().OrderByDescending(static make => make.Arguments.Count));
            Func<Option<T>> declared = methods.OfType<Func<Option<T>>>().FirstOrDefault()
                ?? (shape.Provider is ReflectionTypeShapeProvider ? Facts<T>.Default : static () => None);
            object? constructor = shape.Constructor?.Accept(this, keyed);
            Option<Making<T>> constructed = Optional(constructor as Making<T>);
            Option<Func<T>> parameterless = Optional(constructor as Func<T>);
            Seq<Making<T>> makers = factories + constructed.ToSeq();
            ILookup<Key, Argument> related = makers.Bind(static make => make.Arguments).ToLookup(static argument => argument.Key);
            Option<Making<T>> recorded = constructed.Filter(make => make.Arguments.ForAll(argument => readers.ContainsKey(argument.Key)));
            Option<Making<T>> editing = (recorded || factories.Head).Map(make => make with { Readers = readers });
            Func<Option<T>> seed = () => declared()
                || makers.Choose(static make => make.Defaulted().ToOption()).Head
                || parameterless.Bind(static create => Try.lift(create).Run().ToOption());
            Lazy<Option<T>> defaults = new(seed);
            HashMap<Key, Lazy<StateMember>> members = toHashMap(seen.Map(held =>
                (held.Key, new Lazy<StateMember>(() => held.Member(editing, () => defaults.Value, toSeq(related[held.Key]))))));
            return new Facts<T>(seen, factories, recorded, key => members.Find(key).Map(static held => held.Value), () => seed().Bind(static held => Optional<object>(held)));
        }

        private static StateShape Membered<T>(IObjectTypeShape<T> shape, Facts<T> facts)
            => facts.Recorded.Match<StateShape>(
                Some: make => new Record(facts.Seen.Choose(held => facts.Member(held.Key))) {
                    Source = shape,
                    Make = Some<Making>(make.Joined(facts.Member)),
                    Seeded = facts.Seeded,
                    Lead = Stated<DefaultPropertyAttribute>([shape.AttributeProvider]).Bind(static held => Optional(held.Name)).Bind(name => facts.Member(new Key.Named(name))),
                },
                None: () => new Value(Type.GetTypeCode(typeof(T)) switch {
                    >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Notation,
                    >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Notation,
                    _ => Option<Notation>.None,
                }) {
                    Source = shape,
                    Members = facts.Factories.Head
                        .Map(make => make.Arguments.Choose(argument => facts.Seen.Find(held =>
                            held.Key == argument.Key && held.Fits(argument)).Bind(held => facts.Member(held.Key))))
                        .IfNone([]),
                    Make = facts.Factories.Head.Map(Making (make) => make.Joined(facts.Member)),
                    Seeded = facts.Seeded,
                });

        private static Choice Chosen(ITypeShape shape, Seq<(string Identifier, object Item)> items) {
            HashMap<string, string> titles = toHashMap(toSeq(shape.Type.GetFields(BindingFlags.Public | BindingFlags.Static))
                .Choose(static field => Optional(field.GetCustomAttribute<DisplayAttribute>()?.GetName()).Map(title => (field.Name, title))));
            return new Choice(items.Map(item => (titles.Find(item.Identifier).IfNone(() => Worded(item.Identifier)), item.Identifier, item.Item)).Strict()) { Source = shape };
        }

        private static Seq<StateShape> Closed(ITypeShape shape)
            => shape.Type.IsAbstract && shape.Provider is ReflectionTypeShapeProvider
                ? Derived(shape).Choose(type => Optional(shape.GetAssociatedTypeShape(type))).Map(Of).Strict()
                : [];

        private static Seq<Type> Derived(ITypeShape shape)
            => shape.Type.Assembly == typeof(IsClosedTypeAttribute).Assembly
                ? toSeq(shape.AttributeProvider.GetCustomAttribute<IsClosedTypeAttribute>(inherit: false)?.DerivedTypes ?? [])
                : toSeq(shape.Type.CustomAttributes)
                    .Filter(static attribute => string.Equals(attribute.AttributeType.FullName, typeof(IsClosedTypeAttribute).FullName, StringComparison.Ordinal))
                    .Bind(static attribute => toSeq(attribute.NamedArguments))
                    .Bind(static argument => argument.TypedValue.Value is IEnumerable<CustomAttributeTypedArgument> entries ? toSeq(entries) : [])
                    .Choose(static entry => entry.Value is Type type ? Some(type) : None);

        private static Cases Cased(ITypeShape shape, Seq<StateShape> cases, Option<Marshaling> marshaling) {
            Cases made = new(cases.Map(static held => (Titled([held.Source.AttributeProvider], held.Type.Name), held))) { Source = shape, Marshaling = marshaling };
            return made with { Instances = made.Variants.Choose((index, held) => held.Shape.Seeded().Bind(payload => made.Marshal(index, payload))) };
        }

        private static StateShape Attached<T>(StateShape shape, Facts<T> facts)
            => shape with {
                Member = facts.Member,
                Factories = facts.Factories.Map(static Making (make) => make),
                Key = KeyOf<T>(),
            };

        private static Option<StateShape> KeyOf<T>() {
            Seq<Type> interfaces = toSeq(typeof(T).GetInterfaces());
            Option<Type> keyed = interfaces
                .Find(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IKeyedObject<>))
                .Map(static iface => iface.GenericTypeArguments[0]);
            Option<Type> roundTripFactory = interfaces
                .Filter(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>))
                .Map(static iface => iface.GenericTypeArguments[1])
                .Find(valueType => interfaces.Exists(iface =>
                    iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IConvertible<>) && iface.GenericTypeArguments[0] == valueType));
            Option<Type> anyFactory = interfaces
                .Find(static iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>))
                .Map(static iface => iface.GenericTypeArguments[1]);
            return (keyed || roundTripFactory || anyFactory).Filter(static key => key != typeof(T)).Map(Of);
        }

        private static Fin<TDeclaringType> Ran<TDeclaringType, TArgumentState, TResult>(MethodInvoker<TDeclaringType?, TArgumentState, TResult> invoke, TArgumentState args)
            where TArgumentState : IArgumentState {
            TDeclaringType? target = default;
            try {
                return Try.lift(() => invoke(ref target, ref args)).Run().Bind(static called => called switch {
                    { IsCompletedSuccessfully: true, Result: Fin<TDeclaringType> result } => result,
                    { IsCompletedSuccessfully: true, Result: TDeclaringType value } => value,
                    _ => Fault.Of(SkiaReason.Derived, typeof(TResult)),
                });
            } finally {
                args.Return();
            }
        }
    }

    private sealed record Facts<T>(Seq<Seen<T>> Seen, Seq<Making<T>> Factories, Option<Making<T>> Recorded, Func<Key, Option<StateMember>> Member, Func<Option<object>> Seeded) {
        internal static Func<Option<T>> Default { get; } = Optional(typeof(T).GetProperty(nameof(Default), BindingFlags.Public | BindingFlags.Static))
            .Filter(static held => held.PropertyType == typeof(T))
            .Bind(static held => Optional(held.GetMethod))
            .Map(static getter => getter.CreateDelegate<Func<T>>())
            .Map<Func<Option<T>>>(static read => () => Optional(read()))
            .IfNone(static () => static () => None);
    }

    private sealed record Optioning<TOptional>(ITypeShape Shape) : ITypeShapeFunc {
        public object Invoke<TElement>(ITypeShape<TElement> typeShape, object? state = null)
            => new Optioned<TOptional, TElement>(
                    static () => Converted<Option<TElement>, TOptional>(Option<TElement>.None),
                    static held => Converted<Option<TElement>, TOptional>(Some(held)))
                .Shaped(Shape, typeShape);

        private static TTarget Converted<TFrom, TTarget>(TFrom value) => value is TTarget held ? held : Fault.Of(SkiaReason.Derived, typeof(TTarget)).Throw<TTarget>();
    }
}

internal sealed record Marshaling(Func<int, object, Option<object>> Marshal, Func<object, Option<(int Index, object Payload)>> Unmarshal);

internal abstract record Optioned;

internal abstract record Optioned<TOptional> : Optioned {
    internal abstract TOptional Empty { get; }

    internal abstract Option<TOptional> Lifted(object value);
}

internal sealed record Optioned<TOptional, TElement>(Func<TOptional> Absent, Func<TElement, TOptional> Present) : Optioned<TOptional> {
    internal override TOptional Empty => Absent();

    internal override Option<TOptional> Lifted(object value) => value is TElement held ? Some(Present(held)) : None;

    internal StateShape Shaped(ITypeShape shape, ITypeShape inner)
        => new StateShape.Maybe(inner) { Source = shape, Optional = Some<Optioned>(this), Seeded = () => Optional<object>(Empty) };
}

// --- [OPENINGS] ------------------------------------------------------------------------

#nullable disable
file sealed record Opening<TResult>(IShapeReader<TResult> Reader) : ITypeShapeFunc {
    public object Invoke<T>(ITypeShape<T> typeShape, object state = null) => Reader.Read<T>();
}
#nullable restore
