using System.Collections.Generic;
using System.Formats.Cbor;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Nerdbank.MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using NodaTime.Text;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.SourceGenModel;
using PolyType.Utilities;
using Thinktecture.Internal;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;

[assembly: TypeShapeExtension(typeof(Instant), Marshaler = typeof(Rasm.Data.InstantMarshaler))]
[assembly: TypeShapeExtension(typeof(NodaTime.Duration), Marshaler = typeof(Rasm.Data.DurationMarshaler))]
[assembly: TypeShapeExtension(typeof(LocalDate), Marshaler = typeof(Rasm.Data.LocalDateMarshaler))]
[assembly: TypeShapeExtension(typeof(Index), Marshaler = typeof(Rasm.Data.IndexMarshaler))]
[assembly: TypeShapeExtension(typeof(Option<>), Marshaler = typeof(Rasm.Data.OptionMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Seq<>), Marshaler = typeof(Rasm.Data.SeqMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Lst<>), Marshaler = typeof(Rasm.Data.LstMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Arr<>), Marshaler = typeof(Rasm.Data.ArrMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Set<>), Marshaler = typeof(Rasm.Data.SetMarshaler<>))]
[assembly: TypeShapeExtension(typeof(LanguageExt.HashSet<>), Marshaler = typeof(Rasm.Data.HashSetMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Map<,>), Marshaler = typeof(Rasm.Data.MapMarshaler<,>))]
[assembly: TypeShapeExtension(typeof(HashMap<,>), Marshaler = typeof(Rasm.Data.HashMapMarshaler<,>))]

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<CodecKind, string, ValidationError>))]
public sealed partial class CodecKind {
    public static readonly CodecKind Json = new("json");
    public static readonly CodecKind MsgPack = new("msgpack");
    public static readonly CodecKind Cbor = new("cbor");
}

public sealed record EncodedBytes(CodecKind Kind, ReadOnlyMemory<byte> Bytes);

public closed record StoreCodec<T> {
    public sealed record Json(JsonTypeInfo<T> Info) : StoreCodec<T>;

    public sealed record MsgPack(Option<MessagePackSerializer> Serializer = default, Option<ITypeShapeProvider> Shapes = default) : StoreCodec<T> {
        private static readonly Lazy<ITypeShape<T>> s_shape = new(static () => TypeShapeResolver.ResolveDynamic<T>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<T>());

        private ITypeShape<T> Shape => Shapes.Match(Some: static provider => provider.GetTypeShapeOrThrow<T>(), None: static () => s_shape.Value);

        internal byte[] Encoded(T value) {
            ITypeShape<T> shape = Shape;
            return Serializer.IfNone(() => StoreCodec.MessagePack(shape)).Serialize(in value, shape, CancellationToken.None);
        }

        internal Fin<T> Decoded(ReadOnlyMemory<byte> data) {
            MessagePackReader reader = new(data);
            ITypeShape<T> shape = Shape;
            T? value = Serializer.IfNone(() => StoreCodec.MessagePack(shape)).Deserialize(ref reader, shape, CancellationToken.None);
            return reader.End
                ? Required(value)
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: data.Length - reader.Consumed));
        }
    }

    public sealed record Cbor(Func<CborWriter, T, LanguageExt.Unit> Write, Func<CborReader, Fin<T>> Read) : StoreCodec<T> {
        internal byte[] Encoded(T value) {
            CborWriter writer = new(CborConformanceMode.Canonical);
            _ = Write(writer, value);
            return writer.Encode();
        }

        internal Fin<T> Decoded(ReadOnlyMemory<byte> data) {
            CborReader reader = new(data, CborConformanceMode.Canonical);
            return Read(reader).Bind(value => reader.BytesRemaining is 0 && reader.CurrentDepth is 0
                ? Required(value)
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: reader.BytesRemaining, Depth: reader.CurrentDepth)));
        }
    }

    public static implicit operator StoreCodec<T>(JsonTypeInfo<T> info) => new Json(info);

    public CodecKind Kind
        => this switch {
            Json => CodecKind.Json,
            MsgPack => CodecKind.MsgPack,
            Cbor => CodecKind.Cbor,
        };

    public Fin<EncodedBytes> Encode(T value)
        => value is null
            ? Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)))
            : Try.lift(EncodedBytes () => new(Kind, this switch {
                Json { Info: var info } => JsonSerializer.SerializeToUtf8Bytes(value, info),
                MsgPack pack => pack.Encoded(value),
                Cbor cbor => cbor.Encoded(value),
            }))
                .Run()
                .MapFail(error => Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)), inner: error));

    public Fin<T> Decode(EncodedBytes bytes)
        => Fault.Unless(bytes.Kind == Kind, DataReason.Unreadable, (Codec: Kind, Bytes: bytes.Kind))
            .Bind(_ => Try.lift(Fin<T> () => this switch {
                Json { Info: var info } => Required(JsonSerializer.Deserialize(bytes.Bytes.Span, info)),
                MsgPack pack => pack.Decoded(bytes.Bytes),
                Cbor cbor => cbor.Decoded(bytes.Bytes),
            }).Run())
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T)), inner: error) : error);

    internal Fin<T> Required(T? value) => Optional(value).ToFin(Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    private static readonly ConditionalWeakTable<ITypeShape, MessagePackSerializer> s_serializers = [];

    public static ITypeShapeProvider Shapes { get; } = new AggregatingTypeShapeProvider(
        StoreShapes.GeneratedTypeShapeProvider,
        ReflectionTypeShapeProvider.Create(new() { TypeShapeExtensionAssemblies = [typeof(StoreCodec).Assembly] }));

    public static JsonSerializerOptions JsonOptions(params ReadOnlySpan<IJsonTypeInfoResolver> resolvers)
        => new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = JsonTypeInfoResolver.Combine([LanguageExtJson.Instance, .. resolvers]).WithAddedModifier(static info => toSeq(info.Properties)
                .Filter(static property => property is { Set: null, AssociatedParameter: null })
                .Strict()
                .Iter(property => info.Properties.Remove(property))),
            IncludeFields = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            Converters = { new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()) },
        }.ConfigureForNodaTime(DateTimeZoneProviders.Tzdb);

    public static MessagePackSerializer MessagePack(ITypeShape root, params ReadOnlySpan<IMessagePackConverterFactory> extra)
        => extra.IsEmpty
            ? s_serializers.GetValue(root, static shape => new KeySerializer().Register(shape))
            : new KeySerializer { ConverterFactories = [.. extra] }.Register(root);

#if NET11_0_OR_GREATER
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => options.GetTypeInfo<T>();
#else
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => (JsonTypeInfo<T>)options.GetTypeInfo(typeof(T));
#endif

    internal static MethodInfo Family(Delegate family) => family.Method.GetGenericMethodDefinition();

    internal static TDelegate Closed<TDelegate>(MethodInfo family, Type[] arguments) where TDelegate : Delegate => family.MakeGenericMethod(arguments).CreateDelegate<TDelegate>();

    internal static Option<Type[]> KeyedBy(Type type)
        => Optional(MetadataLookup.FindMetadataForConversion(
                type,
                static factory => !factory.ValueType.IsByRefLike && factory.UseForSerialization is not SerializationFrameworks.None,
                static keyed => !keyed.KeyType.IsByRefLike))
            .Filter(found => found.Type == type
                && typeof(IObjectFactory<,,>).MakeGenericType(found.Type, found.KeyType, found.ValidationErrorType).IsAssignableFrom(type)
                && typeof(IConvertible<>).MakeGenericType(found.KeyType).IsAssignableFrom(type))
            .Map<Type[]>(static found => [found.Type, found.KeyType, found.ValidationErrorType])
        || toSeq(type.GetInterfaces())
            .Find(face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && face.GenericTypeArguments[0] == type
                && !face.GenericTypeArguments[1].IsByRefLike
                && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
            .Map(static face => face.GenericTypeArguments);

    internal static TValue FromKey<TValue, TKey, TError>(TKey key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => (TValue.Validate(key, provider: null, out TValue? item), item) switch {
            (null, { } held) => held,
            (var refusal, _) => throw new FormatException(string.Create(CultureInfo.InvariantCulture, $"{typeof(TValue).Name} refuses {key}: {refusal}")),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class KeyMarshaler<TValue, TKey, TError> : IMarshaler<TValue, TKey>
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError> {
    public TKey? Marshal(TValue? value) => value is null ? default : value.ToValue();

    public TValue? Unmarshal(TKey? value)
        => value switch {
            { } key => StoreCodec.FromKey<TValue, TKey, TError>(key),
            null when !typeof(TValue).IsValueType => default,
            null => throw new FormatException($"{typeof(TValue).Name} received nil"),
        };
}

public sealed class NullableKeyMarshaler<TValue, TKey, TError> : IMarshaler<TValue, TKey?>
    where TValue : class, IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : struct where TError : class, IValidationError<TError> {
    public TKey? Marshal(TValue? value) => value?.ToValue();

    public TValue? Unmarshal(TKey? value) => value is { } key ? StoreCodec.FromKey<TValue, TKey, TError>(key) : null;
}

public sealed class InstantMarshaler : IMarshaler<Instant, Int128> {
    public Int128 Marshal(Instant value) => (value - NodaConstants.UnixEpoch).ToInt128Nanoseconds();

    public Instant Unmarshal(Int128 value) => NodaConstants.UnixEpoch + NodaTime.Duration.FromNanoseconds(value);
}

public sealed class DurationMarshaler : IMarshaler<NodaTime.Duration, Int128> {
    public Int128 Marshal(NodaTime.Duration value) => value.ToInt128Nanoseconds();

    public NodaTime.Duration Unmarshal(Int128 value) => NodaTime.Duration.FromNanoseconds(value);
}

public sealed class LocalDateMarshaler : IMarshaler<LocalDate, string> {
    public string Marshal(LocalDate value) => LocalDatePattern.FullRoundtrip.Format(value);

    public LocalDate Unmarshal(string? value)
        => value switch {
            { } text => LocalDatePattern.FullRoundtrip.Parse(text).Value,
            null => throw new FormatException($"{nameof(LocalDate)} received nil"),
        };
}

public sealed class IndexMarshaler : IMarshaler<Index, (int Value, bool IsFromEnd)> {
    public (int Value, bool IsFromEnd) Marshal(Index value) => (value.Value, value.IsFromEnd);

    public Index Unmarshal((int Value, bool IsFromEnd) value) => new(value.Value, value.IsFromEnd);
}

public sealed class OptionMarshaler<T> : IMarshaler<Option<T>, T[]> {
    public T[] Marshal(Option<T> value) => value.Match<T[]>(Some: static item => [item], None: static () => []);

    public Option<T> Unmarshal(T[]? value)
        => value switch {
            null or [] => None,
            [{ } item] => Some(item),
            [null] => throw new FormatException($"Option<{typeof(T).Name}> received null element"),
            _ => throw new FormatException(string.Create(CultureInfo.InvariantCulture, $"Option<{typeof(T).Name}> expects 0 or 1 element, got {value.Length}")),
        };
}

public sealed class SeqMarshaler<T> : IMarshaler<Seq<T>, T[]> {
    public T[] Marshal(Seq<T> value) => [.. value.AsSpan()];

    public Seq<T> Unmarshal(T[]? value) => toSeq(value);
}

public sealed class LstMarshaler<T> : IMarshaler<Lst<T>, T[]> {
    public T[] Marshal(Lst<T> value) => [.. value];

    public Lst<T> Unmarshal(T[]? value) => toList(value.AsSpan());
}

public sealed class ArrMarshaler<T> : IMarshaler<Arr<T>, T[]> {
    public T[] Marshal(Arr<T> value) => [.. value.AsSpan()];

    public Arr<T> Unmarshal(T[]? value) => toArray(value.AsSpan());
}

public sealed class SetMarshaler<T> : IMarshaler<Set<T>, T[]> {
    public T[] Marshal(Set<T> value) => [.. value];

    public Set<T> Unmarshal(T[]? value) => toSet(value.AsSpan());
}

public sealed class HashSetMarshaler<T> : IMarshaler<LanguageExt.HashSet<T>, T[]> {
    public T[] Marshal(LanguageExt.HashSet<T> value) => [.. value];

    public LanguageExt.HashSet<T> Unmarshal(T[]? value) => toHashSet(value.AsSpan());
}

public sealed class MapMarshaler<TKey, TValue> : IMarshaler<Map<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>> {
    public IReadOnlyDictionary<TKey, TValue> Marshal(Map<TKey, TValue> value) => value;

    public Map<TKey, TValue> Unmarshal(IReadOnlyDictionary<TKey, TValue>? value) => value is null ? [] : LanguageExt.Map.createRange(value);
}

public sealed class HashMapMarshaler<TKey, TValue> : IMarshaler<HashMap<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>> {
    public IReadOnlyDictionary<TKey, TValue> Marshal(HashMap<TKey, TValue> value) => value;

    public HashMap<TKey, TValue> Unmarshal(IReadOnlyDictionary<TKey, TValue>? value) => value is null ? [] : LanguageExt.HashMap.createRange(value);
}

[GenerateShapeFor<EncodedBytes>]
[GenerateShapeFor<Precondition>]
[GenerateShapeFor<Scope>]
[GenerateShapeFor<Page>]
[GenerateShapeFor<ChangeNotice>]
internal sealed partial class StoreShapes;

file sealed class LanguageExtJson : IJsonTypeInfoResolver {
    private static readonly FrozenDictionary<Type, MethodInfo> s_families = new Dictionary<Type, MethodInfo> {
        [typeof(Option<>)] = StoreCodec.Family(Optional<object>),
        [typeof(Seq<>)] = StoreCodec.Family(Sequence<object>),
        [typeof(Lst<>)] = StoreCodec.Family(Listed<object>),
        [typeof(Arr<>)] = StoreCodec.Family(Arrayed<object>),
        [typeof(Set<>)] = StoreCodec.Family(Ordered<object>),
        [typeof(LanguageExt.HashSet<>)] = StoreCodec.Family(Hashed<object>),
        [typeof(Map<,>)] = StoreCodec.Family(Mapped<object, object>),
        [typeof(HashMap<,>)] = StoreCodec.Family(HashMapped<object, object>),
    }.ToFrozenDictionary();

    internal static LanguageExtJson Instance { get; } = new();

    public JsonTypeInfo? GetTypeInfo(Type type, JsonSerializerOptions options)
        => type.IsGenericType && s_families.TryGetValue(type.GetGenericTypeDefinition(), out MethodInfo? family)
            ? StoreCodec.Closed<Func<JsonSerializerOptions, JsonTypeInfo>>(family, type.GenericTypeArguments)(options)
            : null;

    private static JsonTypeInfo<Option<TItem>> Optional<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateValueInfo<Option<TItem>>(options, new OptionJson<TItem>());

    private static JsonTypeInfo<Seq<TItem>> Sequence<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Seq<TItem>, TItem>(options, new(), toSeq);

    private static JsonTypeInfo<Lst<TItem>> Listed<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Lst<TItem>, TItem>(options, new(), toList);

    private static JsonTypeInfo<Arr<TItem>> Arrayed<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Arr<TItem>, TItem>(options, new(), toArray);

    private static JsonTypeInfo<Set<TItem>> Ordered<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Set<TItem>, TItem>(options, new(), toSet);

    private static JsonTypeInfo<LanguageExt.HashSet<TItem>> Hashed<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<LanguageExt.HashSet<TItem>, TItem>(options, new(), toHashSet);

    private static JsonTypeInfo<Map<TKey, TValue>> Mapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
        => JsonMetadataServices.CreateImmutableDictionaryInfo<Map<TKey, TValue>, TKey, TValue>(options, new(), LanguageExt.Map.createRange);

    private static JsonTypeInfo<HashMap<TKey, TValue>> HashMapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
        => JsonMetadataServices.CreateImmutableDictionaryInfo<HashMap<TKey, TValue>, TKey, TValue>(options, new(), LanguageExt.HashMap.createRange);
}

file sealed class OptionJson<T> : JsonConverter<Option<T>> {
    private static readonly bool s_nested = typeof(T).IsGenericType && typeof(T).GetGenericTypeDefinition() == typeof(Option<>);

    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType switch {
            JsonTokenType.Null => None,
            JsonTokenType.StartArray when s_nested => ReadPatch(ref reader, options),
            _ when s_nested => throw new JsonException($"Option<{typeof(T).Name}> expects null or a singleton array"),
            _ => Optional(JsonSerializer.Deserialize<T>(ref reader, options)),
        };

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => {
            if (s_nested)
                writer.WriteStartArray();
            JsonSerializer.Serialize(writer, held, options);
            if (s_nested)
                writer.WriteEndArray();
        }, None: writer.WriteNullValue);

    private static Option<T> ReadPatch(ref Utf8JsonReader reader, JsonSerializerOptions options)
        => reader.Read() && reader.TokenType is not JsonTokenType.EndArray
            && JsonSerializer.Deserialize<T>(ref reader, options) is { } item && reader.Read() && reader.TokenType is JsonTokenType.EndArray
            ? Some(item)
            : throw new JsonException($"Option<{typeof(T).Name}> expects a singleton array");
}

file sealed record KeySerializer : MessagePackSerializer {
    private static readonly MethodInfo s_key = StoreCodec.Family(Key<Revision, string, Fault<DataReason>>);
    private static readonly MethodInfo s_nullable = StoreCodec.Family(NullableKey<Files.OutputVersion, int, Fault<DataReason>>);

    internal KeySerializer Register(ITypeShape root) {
        using DisposableSerializationContext context = CreateSerializationContext(root.Provider, StartingContext.CancellationToken);
        SerializationContext serialization = context.Value;
        return this with {
            Converters = [.. toSeq(Reachable(root, []))
                .GroupBy(static shape => shape.Type)
                .Where(static group => !group.Any(static shape => shape is ISurrogateTypeShape))
                .SelectMany(static group => StoreCodec.KeyedBy(group.Key).AsEnumerable().Select(arguments => (Shape: group.First(), Arguments: arguments)))
                .Select(entry => serialization.GetConverter(StoreCodec.Closed<Func<ITypeShapeProvider, ITypeShape>>(
                    !entry.Shape.Type.IsValueType && entry.Arguments[1].IsValueType ? s_nullable : s_key,
                    entry.Arguments)(entry.Shape.Provider)))],
        };
    }

    private static LanguageExt.HashSet<ITypeShape> Reachable(ITypeShape shape, LanguageExt.HashSet<ITypeShape> seen)
        => seen.Contains(shape) ? seen : Children(shape).Fold(seen.Add(shape), static (visited, child) => Reachable(child, visited));

    private static Seq<ITypeShape> Children(ITypeShape shape)
        => shape switch {
            IUnionTypeShape union => union.BaseType.Cons(toSeq(union.UnionCases).Map(static item => item.UnionCaseType)),
            IObjectTypeShape model => toSeq(model.Properties).Map(static property => property.PropertyType),
            IDictionaryTypeShape map => [map.KeyType, map.ValueType],
            IEnumerableTypeShape items => [items.ElementType],
            IOptionalTypeShape optional => [optional.ElementType],
            ISurrogateTypeShape surrogate => [surrogate.SurrogateType],
            _ => [],
        };

    private static SourceGenSurrogateTypeShape<TValue, TKey> Key<TValue, TKey, TError>(ITypeShapeProvider provider)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => Surrogate(provider, new KeyMarshaler<TValue, TKey, TError>());

    private static SourceGenSurrogateTypeShape<TValue, TKey?> NullableKey<TValue, TKey, TError>(ITypeShapeProvider provider)
        where TValue : class, IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : struct where TError : class, IValidationError<TError>
        => Surrogate(provider, new NullableKeyMarshaler<TValue, TKey, TError>());

    private static SourceGenSurrogateTypeShape<TValue, TKey> Surrogate<TValue, TKey>(ITypeShapeProvider provider, IMarshaler<TValue, TKey> marshaler)
        => new() {
            Provider = provider,
            IsContextual = true,
            Marshaler = marshaler,
            SurrogateTypeFactory = () => provider.GetTypeShape<TKey>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<TKey>(),
        };
}
