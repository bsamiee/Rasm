using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Serialization;
using System.Text.RegularExpressions;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.Utilities;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Mounting;
using Thinktecture.Internal;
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

    private static readonly MultiProviderTypeCache s_shapes = new() { ValueBuilderFactory = static _ => new Shaping() };

    public required ITypeShape Source { get; init; }
    internal Option<Making> Make { get; init; }
    internal Func<Option<object>> Seeded { get; init; } = static () => None;
    internal Func<Key, Option<StateMember>> Member { get; init; } = static _ => None;
    internal Seq<Making> Factories { get; init; }
    public Option<StateShape> Key { get; init; }

    public Type Type => Source.Type;

    public sealed override string ToString() => Type.Name;

    public static StateShape Of<T>() where T : notnull
        => Of(Shaping.GeneratedTypeShapeProvider.GetTypeShape<T>()
            ?? TypeShapeResolver.ResolveDynamic<T>()
            ?? ReflectionTypeShapeProvider.Default.GetTypeShape<T>());

    public static StateShape Of<T, TProvider>() where T : notnull where TProvider : IShapeable<T>
        => Of(TypeShapeResolver.Resolve<T, TProvider>());

    public static StateShape Of(Type type) => Of(Resolved(type));

    public static StateShape Of(Type type, ITypeShapeProvider provider) => Of(provider.GetTypeShapeOrThrow(type));

    public static StateShape Of(ITypeShape shape)
        => s_shapes.GetOrAdd(shape) is StateShape built ? built : Fault.Of(SkiaReason.Derived, shape.Type).Throw<StateShape>();

    private static ITypeShape Resolved(Type type)
        => Shaping.GeneratedTypeShapeProvider.GetTypeShape(type)
            ?? (type.IsDefined(typeof(TypeShapeProviderAttribute), inherit: false) || Implemented(type, typeof(IShapeable<>)).Exists(held => held[0] == type)
                ? new Func<ITypeShape<object>?>(TypeShapeResolver.ResolveDynamic<object>).Method.GetGenericMethodDefinition()
                    .MakeGenericMethod(type).Invoke(obj: null, parameters: null) as ITypeShape
                : null)
            ?? ReflectionTypeShapeProvider.Default.GetTypeShape(type);

    internal static Seq<Type[]> Implemented(Type type, Type definition)
        => toSeq(type.GetInterfaces()).Filter(held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == definition).Map(static held => held.GenericTypeArguments);

    private static ITypeShape Related(ITypeShape origin, Type type) => origin.Provider.GetTypeShape(type) ?? Resolved(type);

    public TResult Read<TResult>(IShapeReader<TResult> reader) => Opened(Source, reader);

    internal static TResult Opened<TResult>(ITypeShape shape, IShapeReader<TResult> reader)
        => shape.Invoke(new Opening<TResult>(reader)) is ValueTuple<TResult> result
            ? result.Item1 : Fault.Of(SkiaReason.Derived, (shape.Type, typeof(TResult))).Throw<TResult>();

    public Option<StateMember> FindMember(Key key) => Member(key);

    public Option<StateMember<TOwner, T>> MemberOf<TOwner, T>(Key key) where TOwner : notnull where T : notnull
        => Member(key).Bind(static held => held is StateMember<TOwner, T> typed ? Some(typed) : None);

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
            ? Some<(Func<T, Seq<TElement>>, Option<Func<Seq<TElement>, T>>)>((
                shape.GetGetEnumerable() switch { var read => held => toSeq(read(held)) },
                shape.ConstructionStrategy switch {
                    CollectionConstructionStrategy.Parameterized => shape.GetParameterizedConstructor() switch {
                        var construct => Some<Func<Seq<TElement>, T>>(items => construct(items.AsSpan(), in options)),
                    },
                    CollectionConstructionStrategy.Mutable => (Create: shape.GetDefaultConstructor(), Append: shape.GetAppender()) switch {
                        var mutable => Some<Func<Seq<TElement>, T>>(items => items.Fold(mutable.Create(in options), (held, item) => {
                            mutable.Append(ref held, item);
                            return held;
                        })),
                    },
                    CollectionConstructionStrategy.None => None,
                }))
            : None;

    public static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> Keys<T, TKey>() where T : notnull where TKey : notnull => Keys<T, TKey>(CultureInfo.InvariantCulture);

    public static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> Keys<T, TKey>(IFormatProvider? provider) where T : notnull where TKey : notnull
        => KeyConversion<T, TKey>.For(provider);

    internal static Option<Type> KeyedType(Type type)
        => MetadataOf(type).Match(
            Some: static metadata => metadata is Metadata.Keyed.ValueObject { KeyType: var key } ? Some(key) : None,
            None: () => type.IsDefined(typeof(SmartEnumAttribute), inherit: false) || !Implemented(type, typeof(ISmartEnum<>)).IsEmpty
                ? None : Implemented(type, typeof(IKeyedObject<>)).Head.Map(static held => held[0]));

    internal static Option<StateShape> KeyOf(ITypeShape source) {
        Type type = source.Type;
        Seq<Type> factories = Implemented(type, typeof(IObjectFactory<,,>)).Map(static held => held[1]);
        return (MetadataOf(type).Bind(static metadata => metadata is Metadata.Keyed held ? Some(held.KeyType) : None)
                || Implemented(type, typeof(IKeyedObject<>)).Head.Map(static held => held[0])
                || factories.Find(key => Implemented(type, typeof(IConvertible<>)).Exists(held => held[0] == key))
                || factories.Head)
            .Filter(key => key != type)
            .Map(key => Of(Related(source, key)));
    }

    private static Option<Metadata> MetadataOf(Type type)
        => !type.IsInterface && !type.ContainsGenericParameters && type.IsAssignableTo(typeof(IMetadataOwner))
            && new Func<Metadata>(ReadMetadata<Metadata>).Method.GetGenericMethodDefinition().MakeGenericMethod(type)
                .Invoke(obj: null, parameters: null) is Metadata metadata
            && metadata.Type == type
            ? Some(metadata)
            : None;

    private static Metadata ReadMetadata<TOwner>() where TOwner : IMetadataOwner => TOwner.Metadata;

    internal Option<Func<TKey, Fin<T>>> DeclaredFactory<T, TKey>() where T : notnull
        => Factories.Choose(static make => make is Making<T> typed ? typed.Factory<TKey>() : None).Head;

    public Option<Func<TKey, Fin<T>>> Factory<T, TKey>(IFormatProvider? provider = null) where T : notnull where TKey : notnull
        => KeyConversion<T, TKey>.Factory(this, provider ?? CultureInfo.InvariantCulture);

    public Fin<T> Built<T>(Func<StateMember, Option<object>> member) where T : notnull
        => from make in Make.Bind(static held => held is Making<T> typed ? Some(typed) : None).ToFin(Fault.Of(SkiaReason.Missing, Type))
           from made in make.Made(make.Parameters.Map(held => member(held) || held.Fallback))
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

    public sealed record Choice(Seq<(string Name, string Identifier, object Item)> Items) : StateShape {
        public bool Flags { get; init; }
    }

    public sealed record Record(Seq<StateMember> Members) : StateShape {
        public Option<StateMember> Lead { get; internal init; }
    }

    public sealed record Cases : StateShape {
        private readonly Seq<(string Name, ITypeShape Shape)> _variants;
        private readonly Lazy<Seq<(string Name, StateShape Shape)>> _resolved;
        private readonly Lazy<Seq<object>> _instances;
        private readonly (Func<int, object, Option<object>> Marshal, Func<object, Option<(int Index, object Payload)>> Unmarshal) _marshaling;

        internal Cases(Seq<(string Name, ITypeShape Shape)> variants,
            Option<(Func<int, object, Option<object>> Marshal, Func<object, Option<(int Index, object Payload)>> Unmarshal)> marshaling = default) {
            _variants = variants;
            _resolved = new(() => _variants.Map(static held => (held.Name, Of(held.Shape))).Strict());
            _instances = new(() => Variants.Choose((index, held) => held.Shape.Seeded().Bind(payload => Marshal(index, payload))).Strict());
            _marshaling = marshaling.IfNone(() => {
                Seq<(Type Type, int Index)> types = variants.Map(static (held, index) => (held.Shape.Type, index)).Strict();
                return (
                    (index, payload) => types.At(index).Filter(held => held.Type.IsInstanceOfType(payload)).Map(_ => payload),
                    value => (types.Find(held => held.Type == value.GetType()) || types.Find(held => held.Type.IsInstanceOfType(value))).Map(held => (held.Index, value)));
            });
        }

        public Seq<(string Name, StateShape Shape)> Variants => _resolved.Value;
        public Seq<object> Instances => _instances.Value;

        public bool HasPayloads => _variants.Exists(variant => !variant.Shape.Type.IsAssignableTo(Type));

        public Option<(int Index, object Payload)> Unmarshal(object value) => _marshaling.Unmarshal(value);

        public Option<object> Marshal(int index, object payload) => _marshaling.Marshal(index, payload);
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

        internal Maybe(ITypeShape inner, Func<object?> empty, Func<object, Option<object>> lifted) {
            (_inner, _instance, Empty, Lifted) = (inner, new(() => Of(inner).Seeded()), empty, lifted);
            Seeded = () => Optional(empty());
        }

        public StateShape Inner => Of(_inner);
        public Option<object> Instance => _instance.Value;
        internal Func<object?> Empty { get; }
        internal Func<object, Option<object>> Lifted { get; }
    }

    // --- [VISITOR]

    [GenerateShapeFor<ScaleCurve>(InferClosedTypePolymorphism = true)]
    [GenerateShapeFor<FrameSchedule>(InferClosedTypePolymorphism = true)]
    [GenerateShapeFor<Waits>]
    private sealed partial class Shaping : TypeShapeVisitor, ITypeShapeFunc {
        public object? Invoke<T>(ITypeShape<T> typeShape, object? state = null) => typeShape.Accept(this, state);

        public override object? VisitObject<T>(IObjectTypeShape<T> objectShape, object? state = null) {
            return Opened(objectShape, new Walk(objectShape, Recognized(objectShape) || typeof(T) switch {
                { IsConstructedGenericType: true } optional when optional.GetGenericTypeDefinition() == typeof(Option<>)
                    && Related(objectShape, optional.GenericTypeArguments[0]) is var inner => Some(Opened(inner, new Optioning(objectShape, inner))),
                var length when length == typeof(UnitsNet.Length) => Measured(Scale.Length.Notation),
                var angle when angle == typeof(UnitsNet.Angle) => Measured(Scale.Angle.Notation),
                var area when area == typeof(UnitsNet.Area) => Measured(new Notation.Spatial(2)),
                var volume when volume == typeof(UnitsNet.Volume) => Measured(new Notation.Spatial(3)),
                var quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                    => Measured(new Notation.Physical(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.UnitKey)),
                var day when day == typeof(NodaTime.LocalDate) => Measured(new Notation.Time(NodaTime.Duration.FromDays(1))),
                var time when time.Assembly == typeof(NodaTime.Duration).Assembly => Measured(new Notation.Time(NodaTime.Duration.FromSeconds(1))),
                var colour when colour.IsAssignableTo(typeof(Unicolour)) => Measured(None),
                { IsAbstract: true } root when objectShape.Provider is ReflectionTypeShapeProvider
                    && ExpandClosed(root, []).Choose(type => Optional(objectShape.GetAssociatedTypeShape(type))).Strict() is { IsEmpty: false } cases
                    => Some<StateShape>(Cased(objectShape, cases)),
                _ => Option<StateShape>.None,
            }));

            Option<StateShape> Measured(Option<Notation> notation) => Some<StateShape>(new Value(notation) { Source = objectShape });
        }

        private static Option<StateShape> Recognized(ITypeShape shape)
            => MetadataOf(shape.Type).Bind(metadata => metadata.Switch(shape,
                keyedValueObject: static (_, _) => None,
                keyedSmartEnum: static (source, held) => held.Items.Value is { Count: > 0 } items
                    ? Some<StateShape>(Chosen(source, toSeq(items).Map(static item => (item.Identifier, item.Item)).Strict())) : None,
                adHocUnion: static (_, _) => None,
                complexValueObject: static (_, _) => None,
                keylessSmartEnum: static (source, held) => held.Items.Value is { Count: > 0 } items
                    ? Some<StateShape>(Chosen(source, toSeq(items).Map(static item => (item.Identifier, item.Item)).Strict())) : None,
                regularUnion: static (source, held) => Some(toSeq(held.TypeMembers).Filter(static type => !type.IsAbstract).Map(type => Related(source, type)).Strict())
                    .Filter(static variants => !variants.IsEmpty).Map<StateShape>(variants => Cased(source, variants))))
                || KeyedType(shape.Type).Filter(key => key != shape.Type).Map(key => Of(Related(shape, key)) with { Source = shape });

        public override object? VisitEnum<TEnum, TUnderlying>(IEnumTypeShape<TEnum, TUnderlying> enumShape, object? state = null)
            => Chosen(enumShape, toSeq(enumShape.Members).Map(static entry => (entry.Key, (object)Unsafe.BitCast<TUnderlying, TEnum>(entry.Value))).Strict(), enumShape.IsFlags);

        public override object? VisitOptional<TOptional, TElement>(IOptionalTypeShape<TOptional, TElement> optionalShape, object? state = null)
            => new Maybe(optionalShape.ElementType, () => optionalShape.GetNoneConstructor()(),
                held => held is TElement item ? Optional<object>(optionalShape.GetSomeConstructor()(item)) : None) { Source = optionalShape };

        public override object? VisitEnumerable<TEnumerable, TElement>(IEnumerableTypeShape<TEnumerable, TElement> enumerableShape, object? state = null)
            => new Sequence(enumerableShape.ElementType) { Source = enumerableShape, Set = enumerableShape.IsSetType };

        public override object? VisitDictionary<TDictionary, TKey, TValue>(IDictionaryTypeShape<TDictionary, TKey, TValue> dictionaryShape, object? state = null)
            => new Mapping(dictionaryShape.KeyType, dictionaryShape.ValueType) {
                Source = dictionaryShape,
                Indexed = new DictionaryForm<TDictionary, TKey, TValue>(dictionaryShape),
            };

        public override object? VisitSurrogate<T, TSurrogate>(ISurrogateTypeShape<T, TSurrogate> surrogateShape, object? state = null) {
            Option<StateShape> key = KeyOf(surrogateShape) || (typeof(TSurrogate) != typeof(T) ? Some(Of(surrogateShape.SurrogateType)) : None);
            return Recognized(surrogateShape).IfNone(() => key.IfNone(() => Of(surrogateShape.SurrogateType))) with { Source = surrogateShape, Key = key };
        }

        public override object? VisitUnion<TUnion>(IUnionTypeShape<TUnion> unionShape, object? state = null) {
            Getter<TUnion, int> index = unionShape.GetGetUnionCaseIndex();
            Seq<(Func<object, Option<object>> Marshal, Func<TUnion, Option<object>> Unmarshal)> cases = toSeq(unionShape.UnionCases)
                .Choose(held => held.Accept(this) is ValueTuple<Func<object, Option<object>>, Func<TUnion, Option<object>>> pair ? Some(pair) : None).Strict();
            Cases cased = new(
                toSeq(unionShape.UnionCases).Map(static held => (Titled([held.UnionCaseType.AttributeProvider], held.Name), held.UnionCaseType)).Strict(),
                Some<(Func<int, object, Option<object>>, Func<object, Option<(int, object)>>)>((
                    (at, payload) => cases.At(at).Bind(held => held.Marshal(payload)),
                    value => value is TUnion union
                        ? from at in Try.lift(() => index(ref union)).Run().ToOption().Filter(static position => position >= 0)
                          from payload in cases.At(at).Bind(held => held.Unmarshal(union))
                          select (at, payload)
                        : None))) { Source = unionShape };
            return unionShape.BaseType is IObjectTypeShape<TUnion> baseShape ? Opened(baseShape, new Walk(baseShape, Some<StateShape>(cased))) : cased;
        }

        public override object? VisitUnionCase<TUnionCase, TUnion>(IUnionCaseShape<TUnionCase, TUnion> unionCaseShape, object? state = null) {
            IMarshaler<TUnionCase, TUnion> marshaler = unionCaseShape.Marshaler;
            return ValueTuple.Create<Func<object, Option<object>>, Func<TUnion, Option<object>>>(
                payload => payload is TUnionCase held ? Optional<object>(marshaler.Marshal(held)) : None,
                union => Optional<object>(marshaler.Unmarshal(union)));
        }

        public override object? VisitFunction<TFunction, TArgumentState, TResult>(IFunctionTypeShape<TFunction, TArgumentState, TResult> functionShape, object? state = null)
            => new Value(None) { Source = functionShape };

        private static Choice Chosen(ITypeShape shape, Seq<(string Identifier, object Item)> items, bool flags = false) {
            HashMap<string, string> titles = toHashMap(toSeq(shape.Type.GetFields(BindingFlags.Public | BindingFlags.Static))
                .Bind(static field => Optional(field.GetCustomAttribute<DisplayAttribute>()?.GetName()).ToSeq()
                    .Bind(title => Seq(field.Name, field.GetCustomAttribute<EnumMemberShapeAttribute>()?.Name, field.GetCustomAttribute<EnumMemberAttribute>()?.Value)
                        .Choose(static name => Optional(name)).Distinct().Map(name => (Name: name, Title: title))))
                .AsEnumerable().DistinctBy(static entry => entry.Name, StringComparer.Ordinal));
            return new Choice(items.Map(item => (titles.Find(item.Identifier).IfNone(() => Worded(item.Identifier)), item.Identifier, item.Item)).Strict()) {
                Source = shape,
                Flags = flags,
            };
        }

        private static Seq<Type> ExpandClosed(Type current, LanguageExt.HashSet<Type> seen)
            => seen.Contains(current)
                ? []
                : toSeq(current.CustomAttributes)
                    .Filter(static attribute => string.Equals(attribute.AttributeType.FullName, typeof(IsClosedTypeAttribute).FullName, StringComparison.Ordinal))
                    .Bind(static attribute => toSeq(attribute.NamedArguments))
                    .Filter(static argument => string.Equals(argument.MemberName, nameof(IsClosedTypeAttribute.DerivedTypes), StringComparison.Ordinal))
                    .Bind(static argument => argument.TypedValue.Value switch {
                        IEnumerable<CustomAttributeTypedArgument> entries => toSeq(entries).Choose(static entry => entry.Value is Type derived ? Some(derived) : None),
                        _ => [],
                    })
                    .Bind(derived => derived.IsAbstract ? ExpandClosed(derived, seen.TryAdd(current)) : Seq(derived));

        private static Cases Cased(ITypeShape shape, Seq<ITypeShape> cases)
            => new(cases.Map(static held => (Titled([held.AttributeProvider], held.Type.Name), held)).Strict()) { Source = shape };
    }

    private sealed record Optioning(ITypeShape Shape, ITypeShape Inner) : IShapeReader<StateShape> {
        public StateShape Read<T>() where T : notnull
            => new Maybe(Inner, static () => Option<T>.None, static held => held is T item ? Optional<object>(Some(item)) : None) { Source = Shape };
    }
}

// --- [OPENINGS] ------------------------------------------------------------------------

file sealed record Opening<TResult>(IShapeReader<TResult> Reader) : ITypeShapeFunc {
    public object Invoke<T>(ITypeShape<T> typeShape, object? state = null) => ValueTuple.Create(Bound<T>.Call(Reader));

    private static TResult Read<T>(IShapeReader<TResult> reader) where T : notnull => reader.Read<T>();

    private static class Bound<T> {
        internal static Func<IShapeReader<TResult>, TResult> Call { get; } =
            new Func<IShapeReader<TResult>, TResult>(Read<object>).Method.GetGenericMethodDefinition()
                .MakeGenericMethod(typeof(T)).CreateDelegate<Func<IShapeReader<TResult>, TResult>>();
    }
}
