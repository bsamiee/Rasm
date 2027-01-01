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
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Thinktecture.Internal;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IShapeReader<TResult> {
    public TResult Read<T>() where T : notnull;
}

public closed partial record StateShape {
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
        private sealed record Constant(ITypeShape Root, object Item) : IShapeReader<StateShape> {
            public StateShape Read<T>() where T : notnull
                => new Record([]) { Source = Root, Make = Some<Making>(new Making<T>([], _ => (T)Item)), Seeded = () => Some(Item) };
        }

        private readonly Seq<(string Name, string Identifier, ITypeShape Shape)> _types;
        private readonly Lazy<Seq<StateShape>> _typed;
        private readonly Lazy<Seq<(string Name, string Identifier, object Item)>> _members;
        private readonly Lazy<Seq<(string Name, string Identifier, StateShape Shape)>> _variants;
        private readonly Lazy<Seq<object>> _instances;
        private readonly (Func<int, object, Option<object>> Marshal, Func<object, Option<(int Index, object Payload)>> Unmarshal) _marshaling;

        internal Cases(ITypeShape root, Seq<(string Name, string Identifier, ITypeShape Shape)> cases,
            Option<(Func<int, object, Option<object>> Marshal, Func<object, Option<(int Index, object Payload)>> Unmarshal)> marshaling = default) {
            _types = cases;
            _typed = new(() => _types.Map(static held => Of(held.Shape)).Strict());
            _members = new(() => ClosedRecord.Members(root.Type));
            _variants = new(() => (_types.Map((held, index) => (held.Name, held.Identifier, Shape: Typed[index]))
                + _members.Value.Map(held => (held.Name, held.Identifier, Shape: Opened(root, new Constant(root, held.Item))))).Strict());
            _instances = new(() => Variants.Choose((index, held) => held.Shape.Seeded().Bind(payload => Marshal(index, payload))).Strict());
            _marshaling = marshaling.IfNone(() => {
                Seq<(Type Type, int Index)> types = cases.Map(static (held, index) => (held.Shape.Type, index)).Strict();
                return (
                    (index, payload) => types.At(index).Filter(held => held.Type.IsInstanceOfType(payload)).Map(_ => payload),
                    value => (types.Find(held => held.Type == value.GetType()) || types.Find(held => held.Type.IsInstanceOfType(value))).Map(held => (held.Index, value)));
            });
        }

        public Seq<(string Name, string Identifier, StateShape Shape)> Variants => _variants.Value;
        public Seq<object> Instances => _instances.Value;
        internal Seq<StateShape> Typed => _typed.Value;
        public bool HasPayloads => _types.Exists(held => !held.Shape.Type.IsAssignableTo(Type));

        public Option<(int Index, object Payload)> Unmarshal(object value)
            => _marshaling.Unmarshal(value) || _members.Value.Map((held, index) => (Index: _types.Count + index, Payload: held.Item)).Find(held => held.Payload.Equals(value));

        public Option<object> Marshal(int index, object payload)
            => index < _types.Count ? _marshaling.Marshal(index, payload) : _members.Value.At(index - _types.Count).Map(static held => held.Item);
    }

    public sealed record Sequence : StateShape {
        private readonly ITypeShape _element;

        public bool Set { get; init; }
        public Func<object?, Fin<Seq<object?>>> ToItems { get; }
        public Func<Seq<object?>, Fin<object>> FromItems { get; }

        internal Sequence(ITypeShape element, Func<object?, Fin<Seq<object?>>> read, Func<Seq<object?>, Fin<object>> make)
            => (_element, ToItems, FromItems) = (element, read, make);

        public StateShape Element => Of(_element);
    }

    public sealed record Mapping : StateShape {
        private readonly ITypeShape _index;
        private readonly ITypeShape _element;

        internal Indexed Indexed { get; }

        internal Mapping(ITypeShape index, ITypeShape element, Indexed indexed) => (_index, _element, Indexed) = (index, element, indexed);

        public StateShape Index => Of(_index);
        public StateShape Element => Of(_element);

        public Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary) => Indexed.ToEntries(dictionary);
        public Fin<object> FromEntries(Seq<(object Key, object? Value)> entries) => Indexed.FromEntries(entries);
    }

    public sealed record Maybe : StateShape {
        private readonly ITypeShape _inner;
        private readonly Lazy<Option<object>> _instance;

        public Func<object?> Empty { get; }
        public Func<object, Option<object>> Lifted { get; }
        public Func<object?, Option<object>> Present { get; }

        internal Maybe(ITypeShape inner, Func<object?> empty, Func<object, Option<object>> lifted, Func<object?, Option<object>> present) {
            (_inner, _instance, Empty, Lifted) = (inner, new(() => Of(inner).Seeded()), empty, lifted);
            Present = present;
            Seeded = () => Optional(empty());
        }

        public StateShape Inner => Of(_inner);
        public Option<object> Instance => _instance.Value;
    }

    [GenerateShapeFor<ScaleCurve>(InferClosedTypePolymorphism = true)]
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
                var map when map == typeof(Colourmap) => Some<StateShape>(Chosen(objectShape, ColourmapJson.Published)),
                { IsAbstract: true } root when objectShape.Provider is ReflectionTypeShapeProvider && ClosedRecord.Below(root) is { IsEmpty: false } below
                    => Some<StateShape>(Cased(objectShape, below)),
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
                regularUnion: static (source, held) => Some(toSeq(held.TypeMembers).Strict())
                    .Filter(static types => types.Exists(static type => !type.IsAbstract)).Map<StateShape>(types => Cased(source, types))))
                || KeyedType(shape.Type).Filter(key => key != shape.Type).Map(key => Of(Related(shape, key)) with { Source = shape });

        public override object? VisitEnum<TEnum, TUnderlying>(IEnumTypeShape<TEnum, TUnderlying> enumShape, object? state = null)
            => Chosen(enumShape, toSeq(enumShape.Members).Map(static entry => (entry.Key, (object)Unsafe.BitCast<TUnderlying, TEnum>(entry.Value))).Strict(), enumShape.IsFlags);

        public override object? VisitOptional<TOptional, TElement>(IOptionalTypeShape<TOptional, TElement> optionalShape, object? state = null) {
            Func<TOptional> empty = optionalShape.GetNoneConstructor();
            Func<TElement, TOptional> some = optionalShape.GetSomeConstructor();
            OptionDeconstructor<TOptional, TElement> read = optionalShape.GetDeconstructor();
            return new Maybe(optionalShape.ElementType, () => empty(), held => held is TElement item ? Optional<object>(some(item)) : None,
                held => held is TOptional value && read(value, out TElement? item) ? Optional<object>(item) : None) { Source = optionalShape };
        }

        public override object? VisitEnumerable<TEnumerable, TElement>(IEnumerableTypeShape<TEnumerable, TElement> enumerableShape, object? state = null) {
            Func<TEnumerable, IEnumerable<TElement>>? read = enumerableShape.IsAsyncEnumerable ? null : enumerableShape.GetGetEnumerable();
            Option<Func<Seq<TElement?>, TEnumerable>> build = Constructor((IEnumerableTypeShape<TEnumerable, TElement?>)enumerableShape, default);
            return new Sequence(enumerableShape.ElementType,
                value => value is TEnumerable collection && read is not null
                    ? Try.lift(() => toSeq(read(collection)).Map(static object? (item) => item).Strict()).Run()
                    : Fault.Of(EditingReason.Unfit, (value?.GetType(), typeof(TEnumerable))),
                values => from make in build.ToFin(Fault.Of(EditingReason.Missing, typeof(TEnumerable)))
                          from items in values.Traverse(static item => item switch {
                              TElement element => element,
                              null when default(TElement) is null => Fin.Succ<TElement?>(value: default),
                              _ => Fault.Of(EditingReason.Unfit, (item?.GetType(), typeof(TElement))),
                          }).As()
                          from made in Try.lift(() => Optional<object>(make(items)).ToFin(Fault.Of(EditingReason.Unfit, typeof(TEnumerable)))).Run()
                          select made) { Source = enumerableShape, Set = enumerableShape.IsSetType };
        }

        public override object? VisitDictionary<TDictionary, TKey, TValue>(IDictionaryTypeShape<TDictionary, TKey, TValue> dictionaryShape, object? state = null)
            => new Mapping(dictionaryShape.KeyType, dictionaryShape.ValueType, new DictionaryForm<TDictionary, TKey, TValue>(dictionaryShape)) { Source = dictionaryShape };

        public override object? VisitSurrogate<T, TSurrogate>(ISurrogateTypeShape<T, TSurrogate> surrogateShape, object? state = null) {
            Option<StateShape> key = KeyOf(surrogateShape) || (typeof(TSurrogate) != typeof(T) ? Some(Of(surrogateShape.SurrogateType)) : None);
            return Recognized(surrogateShape).IfNone(() => key.IfNone(() => Of(surrogateShape.SurrogateType))) with { Source = surrogateShape, Key = key };
        }

        public override object? VisitUnion<TUnion>(IUnionTypeShape<TUnion> unionShape, object? state = null) {
            Getter<TUnion, int> index = unionShape.GetGetUnionCaseIndex();
            Seq<(Func<object, Option<object>> Marshal, Func<TUnion, Option<object>> Unmarshal)> cases = toSeq(unionShape.UnionCases)
                .Choose(held => held.Accept(this) is ValueTuple<Func<object, Option<object>>, Func<TUnion, Option<object>>> pair ? Some(pair) : None).Strict();
            Cases cased = new(unionShape,
                toSeq(unionShape.UnionCases).Map(static held => (Titled([held.UnionCaseType.AttributeProvider], held.Name), held.Name, held.UnionCaseType)).Strict(),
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

        private static Cases Cased(ITypeShape shape, Seq<Type> below)
            => new(shape, below.Filter(held => ClosedRecord.Offers(shape.Type, held)).Map(held => Related(shape, held))
                .Map(held => (Titled([held.AttributeProvider], held.Type.Name), ClosedRecord.Identifier(shape.Type, held.Type), held)).Strict()) { Source = shape };
    }

    private sealed record Optioning(ITypeShape Shape, ITypeShape Inner) : IShapeReader<StateShape> {
        public StateShape Read<T>() where T : notnull
            => new Maybe(Inner, static () => Option<T>.None, static held => held is T item ? Optional<object>(Some(item)) : None,
                static held => held is Option<T> option ? option.Map(static object (inner) => inner) : Optional(held)) { Source = Shape };
    }

    private static readonly MultiProviderTypeCache s_shapes = new() { ValueBuilderFactory = static _ => new Shaping() };

    public required ITypeShape Source { get; init; }
    internal Option<Making> Make { get; init; }
    internal Func<Option<object>> Seeded { get; init; } = static () => None;
    internal Func<Key, Option<StateMember>> Member { get; init; } = static _ => None;
    internal Seq<Making> Factories { get; init; }
    public Option<StateShape> Key { get; init; }

    public Type Type => Source.Type;

    internal Option<IDomains> Naming
        => this switch {
            Record when !Implemented(Type, typeof(INamedValues<>)).IsEmpty => Seeded().Bind(static held => held is IDomains named ? Some(named) : None),
            Maybe { Inner: Record inner } => inner.Naming,
            Value or Choice or Record or Cases or Sequence or Mapping or Maybe => None,
        };

    public sealed override string ToString() => Type.Name;

    // --- [SHAPES]

    public static StateShape Of<T>() where T : notnull
        => Of(Shaping.GeneratedTypeShapeProvider.GetTypeShape<T>()
            ?? TypeShapeResolver.ResolveDynamic<T>()
            ?? ReflectionTypeShapeProvider.Default.GetTypeShape<T>());

    public static StateShape Of(Type type) => Of(Resolved(type));

    public static StateShape Of(ITypeShape shape)
        => s_shapes.GetOrAdd(shape) is StateShape built ? built : Fault.Of(EditingReason.Unreadable, shape.Type).Throw<StateShape>();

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
            ? result.Item1 : Fault.Of(EditingReason.Unfit, (shape.Type, typeof(TResult))).Throw<TResult>();

    public Option<StateMember> FindMember(Key key) => Member(key);

    // --- [NAMES]

    [GeneratedRegex(@"(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})")]
    private static partial Regex Boundaries { get; }

    public static string Worded(string name) => Boundaries.Replace(name, " ");

    public Option<string> Named(object value)
        => this switch {
            Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name),
            Cases cased => cased.Unmarshal(value).Bind(row => cased.Variants.At(row.Index)).Map(static held => held.Name),
            Maybe maybe => maybe.Present(value).Match(Some: maybe.Inner.Named, None: static () => Some(nameof(None))),
            Record when value is IDomains { Title: { IsSome: true } title } => title,
            Record { Naming.IsSome: true } => Some(Worded(Type.Name)),
            Value or Record or Sequence or Mapping => None,
        };

    internal static Option<TAttribute> Stated<TAttribute>(Seq<IGenericCustomAttributeProvider> sources) where TAttribute : Attribute
        => sources.Choose(static source => Optional(source.GetCustomAttribute<TAttribute>(inherit: true))).Head;

    internal static string Titled(Seq<IGenericCustomAttributeProvider> sources, string name)
        => Stated<DisplayAttribute>(sources).Bind(static held => Optional(held.GetName())).IfNone(() => Worded(name));

    // --- [FACTORIES]

    public Seq<StateMember> Stored
        => this switch {
            Record { Members: var members } => members.Filter(static member => member.Settable),
            Value { Members: var members } => members.Filter(static member => member.Settable),
            Choice or Cases or Sequence or Mapping or Maybe => [],
        };

    public Seq<StateMember> Parameters => Make.Map(static make => make.Parameters).IfNone([]);

    public static Option<(Func<T, Seq<TElement>> Items, Option<Func<Seq<TElement>, T>> Made)> Collection<T, TElement>(
        CollectionConstructionOptions<TElement> options = default) where T : notnull
        => Of<T>() is Sequence { Source: IEnumerableTypeShape<T, TElement> { IsAsyncEnumerable: false } shape }
            ? Some<(Func<T, Seq<TElement>>, Option<Func<Seq<TElement>, T>>)>((
                shape.GetGetEnumerable() switch { var read => held => toSeq(read(held)) },
                Constructor(shape, options)))
            : None;

    private static Option<Func<Seq<TElement>, T>> Constructor<T, TElement>(IEnumerableTypeShape<T, TElement> shape, CollectionConstructionOptions<TElement> options)
        => shape.ConstructionStrategy switch {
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
        };

    public static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> Keys<T, TKey>(IFormatProvider? provider = null) where T : notnull where TKey : notnull
        => KeyConversion<T, TKey>.For(provider ?? CultureInfo.InvariantCulture);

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

    public Option<Func<TKey, Fin<T>>> Factory<T, TKey>(IFormatProvider? provider = null) where T : notnull where TKey : notnull
        => KeyConversion<T, TKey>.Factory(this, provider ?? CultureInfo.InvariantCulture);

    internal Option<Func<TKey, Fin<T>>> DeclaredFactory<T, TKey>() where T : notnull
        => Factories.Choose(static make => make is Making<T> typed ? typed.Factory<TKey>() : None).Head;

    public Fin<T> Built<T>(Func<StateMember, Option<object>> member) where T : notnull
        => from make in Make.Bind(static held => held is Making<T> typed ? Some(typed) : None).ToFin(Fault.Of(EditingReason.Missing, Type))
           from made in make.Made(make.Parameters.Map(held => member(held) || held.Fallback))
           from whole in Stored
               .Filter(held => !make.Parameters.Exists(parameter => parameter.Key == held.Key))
               .Choose(held => member(held).Map(value => (Member: held, Value: value)))
               .FoldM(made, static (owner, row) => row.Member.Written(owner, row.Value))
               .As()
           select whole;
}

internal abstract record Indexed {
    public abstract Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary);
    public abstract Fin<object> FromEntries(Seq<(object Key, object? Value)> entries);
}

internal sealed record DictionaryForm<TDictionary, TKey, TValue> : Indexed where TKey : notnull {
    private readonly IDictionaryTypeShape<TDictionary, TKey, TValue?> _shape;

    internal DictionaryForm(IDictionaryTypeShape<TDictionary, TKey, TValue> shape) => _shape = (IDictionaryTypeShape<TDictionary, TKey, TValue?>)shape;

    public Seq<KeyValuePair<TKey, TValue?>> Pairs(TDictionary held) => toSeq(Read(held));
    public Option<TValue> Find(TDictionary held, TKey key) => Read(held).TryGetValue(key, out TValue? found) ? Optional(found) : None;

    public CollectionConstructionOptions<TKey> Options(TDictionary held) {
        Option<object> comparer = _shape.SupportedComparer is CollectionComparerOptions.None
            ? None
            : Optional(held?.GetType()).ToSeq().Bind(static type => toSeq(type.GetProperties(BindingFlags.Public | BindingFlags.Instance)))
                .Find(static property => property is { CanRead: true, Name: nameof(Dictionary<,>.Comparer) or nameof(ImmutableDictionary<,>.KeyComparer) })
                .Bind(property => Optional(property.GetValue(held)));
        return _shape.SupportedComparer switch {
            CollectionComparerOptions.EqualityComparer => new() { EqualityComparer = comparer.ValueUnsafe() as IEqualityComparer<TKey> },
            CollectionComparerOptions.Comparer => new() { Comparer = comparer.ValueUnsafe() as IComparer<TKey> },
            CollectionComparerOptions.None => default,
        };
    }

    public Option<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>> Made(CollectionConstructionOptions<TKey> options = default)
        => _shape.ConstructionStrategy switch {
            CollectionConstructionStrategy.Parameterized
                => Some<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>(pairs => _shape.GetParameterizedConstructor()(pairs.AsSpan(), in options)),
            CollectionConstructionStrategy.Mutable
                => Some<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>(pairs => pairs.Fold(_shape.GetDefaultConstructor()(in options), (made, pair) => {
                    _shape.GetInserter()(ref made, pair.Key, pair.Value);
                    return made;
                })),
            CollectionConstructionStrategy.None => None,
        };

    public Option<Func<TDictionary, TKey, TValue?, TDictionary>> Put
        => Made().Map<Func<TDictionary, TKey, TValue?, TDictionary>>(_ => (held, key, value) =>
            held is IImmutableDictionary<TKey, TValue?> immutable && immutable.SetItem(key, value) is TDictionary updated
                ? updated
                : Made(Options(held)).Map(make => {
                    Func<TKey, bool> matches = Read(make([KeyValuePair.Create(key, value)])).ContainsKey;
                    Seq<KeyValuePair<TKey, TValue?>> pairs = Pairs(held).Strict();
                    return make(pairs.Exists(pair => matches(pair.Key))
                        ? pairs.Map(pair => matches(pair.Key) ? KeyValuePair.Create(pair.Key, value) : pair).Strict()
                        : pairs.Add(KeyValuePair.Create(key, value)));
                }).IfNone(held));

    public override Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary)
        => dictionary is TDictionary held
            ? Pairs(held).Map<(object Key, object? Value)>(static pair => (pair.Key, pair.Value))
            : Fault.Of(EditingReason.Unfit, (dictionary?.GetType(), typeof(TDictionary)));

    public override Fin<object> FromEntries(Seq<(object Key, object? Value)> entries)
        => from make in Made().ToFin(Fault.Of(EditingReason.Missing, typeof(TDictionary)))
           from pairs in entries.Traverse(static entry => entry switch {
               (TKey key, TValue value) => Fin.Succ(KeyValuePair.Create(key, value)),
               (TKey key, null) when default(TValue) is null => KeyValuePair.Create<TKey, TValue?>(key, default),
               var (key, value) => Fault.Of(EditingReason.Unfit, (key.GetType(), value?.GetType(), typeof(TDictionary))),
           }).As()
           from made in Try.lift(() => Optional<object>(make(pairs)).ToFin(Fault.Of(EditingReason.Unfit, typeof(TDictionary)))).Run()
           select made;

    private IReadOnlyDictionary<TKey, TValue?> Read(TDictionary held) => _shape.GetGetDictionary()(held);
}

file sealed record Opening<TResult>(IShapeReader<TResult> Reader) : ITypeShapeFunc {
    private static class Bound<T> {
        internal static Func<IShapeReader<TResult>, TResult> Call { get; } =
            new Func<IShapeReader<TResult>, TResult>(Read<object>).Method.GetGenericMethodDefinition()
                .MakeGenericMethod(typeof(T)).CreateDelegate<Func<IShapeReader<TResult>, TResult>>();
    }

    public object Invoke<T>(ITypeShape<T> typeShape, object? state = null) => ValueTuple.Create(Bound<T>.Call(Reader));

    private static TResult Read<T>(IShapeReader<TResult> reader) where T : notnull => reader.Read<T>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeyConversion<T, TKey> where T : notnull where TKey : notnull {
    private static readonly Option<Func<TKey, IFormatProvider?, Fin<T>>> s_factory =
        StateShape.Implemented(typeof(T), typeof(IObjectFactory<,,>)).Find(static held => held[0] == typeof(T) && held[1] == typeof(TKey))
                .Bind(static held => Closed(nameof(Validated), held))
            || (typeof(TKey) == typeof(string) ? StateShape.Implemented(typeof(T), typeof(IParsable<>)).Find(static held => held[0] == typeof(T)) : None)
                .Bind(static held => Closed(nameof(Parsed), held));

    private static readonly Lazy<Option<(Func<T, TKey> ToKey, Func<TKey, IFormatProvider?, Fin<T>> FromKey)>> s_form = new(static () => {
        StateShape shape = StateShape.Of<T>();
        return (typeof(T).IsAssignableTo(typeof(IConvertible<TKey>))
                ? (s_factory || shape.DeclaredFactory<T, TKey>().Map<Func<TKey, IFormatProvider?, Fin<T>>>(static make => (key, _) => make(key)))
                    .Map<(Func<T, TKey>, Func<TKey, IFormatProvider?, Fin<T>>)>(static make => (static value => ((IConvertible<TKey>)value).ToValue(), make))
                : None)
            || (shape.Source is ISurrogateTypeShape<T, TKey> { Marshaler: var marshaler }
                ? Some<(Func<T, TKey>, Func<TKey, IFormatProvider?, Fin<T>>)>((
                    value => marshaler.Marshal(value) is { } key ? key : Fault.Of(EditingReason.Missing, typeof(TKey)).Throw<TKey>(),
                    (key, _) => Unmarshal(marshaler, key)))
                : None);
    });

    internal static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> For(IFormatProvider? provider)
        => s_form.Value.Map(held => (held.ToKey, new Func<TKey, Fin<T>>(key => held.FromKey(key, provider))));

    internal static Option<Func<TKey, Fin<T>>> Factory(StateShape shape, IFormatProvider? provider)
        => shape.Type == typeof(T)
            ? shape.DeclaredFactory<T, TKey>()
                || s_factory.Map<Func<TKey, Fin<T>>>(make => key => make(key, provider))
                || (shape.Source is ISurrogateTypeShape<T, TKey> { Marshaler: var marshaler }
                    ? Some<Func<TKey, Fin<T>>>(key => Unmarshal(marshaler, key)) : None)
            : None;

    private static Option<Func<TKey, IFormatProvider?, Fin<T>>> Closed(string method, Type[] arguments)
        => Optional(typeof(KeyConversion<T, TKey>).GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static))
            .Map(held => held.MakeGenericMethod(arguments).CreateDelegate<Func<TKey, IFormatProvider?, Fin<T>>>());

    private static Fin<TItem> Validated<TItem, TValue, TError>(TValue key, IFormatProvider? provider)
        where TItem : notnull, IObjectFactory<TItem, TValue, TError> where TValue : notnull where TError : class, IValidationError<TError>
        => TItem.Validate(key, provider, out TItem? item) switch {
            null when item is not null => item,
            Error error => Fault.Of(EditingReason.Unreadable, key, inner: error),
            var error => Fault.Of(EditingReason.Unreadable, (key, error)),
        };

    private static Fin<TItem> Parsed<TItem>(string key, IFormatProvider? provider) where TItem : notnull, IParsable<TItem>
        => TItem.TryParse(key, provider, out TItem? item) && item is not null ? item : Fault.Of(EditingReason.Unreadable, key);

    private static Fin<T> Unmarshal(IMarshaler<T, TKey> marshaler, TKey key)
        => Try.lift(() => marshaler.Unmarshal(key)).Run()
            .MapFail(error => Fault.Of(EditingReason.Unreadable, key, inner: error))
            .Bind(made => Optional(made).ToFin(Fault.Of(EditingReason.Unreadable, key)));
}
