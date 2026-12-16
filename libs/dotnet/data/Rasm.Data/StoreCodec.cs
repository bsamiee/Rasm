using System.Collections.Generic;
using System.Formats.Cbor;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using MessagePack;
using MessagePack.Formatters;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using Rasm.Data.Records;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class CodecKind {
    public static readonly CodecKind Json = new("json");
    public static readonly CodecKind MsgPack = new("msgpack");
    public static readonly CodecKind Cbor = new("cbor");
}

[MessagePackObject(true)]
public sealed record EncodedBytes(CodecKind Kind, ReadOnlyMemory<byte> Bytes);

public closed record StoreCodec<T> {
    public sealed record Json(JsonTypeInfo<T> Info) : StoreCodec<T>;

    public sealed record MsgPack(Option<MessagePackSerializerOptions> Options = default) : StoreCodec<T>;

    public sealed record Cbor(Func<CborWriter, T, Unit> Write, Func<CborReader, Fin<T>> Read) : StoreCodec<T> {
        internal byte[] Encoded(T value) {
            CborWriter writer = new(new CborWriterOptions { ConformanceMode = CborConformanceMode.Canonical });
            _ = Write(writer, value);
            return writer.Encode();
        }

        internal Fin<T> Decoded(ReadOnlyMemory<byte> data) {
            CborReader reader = new(data, new CborReaderOptions { ConformanceMode = CborConformanceMode.Canonical });
            return Read(reader).Bind(value => Fault.Unless(reader.BytesRemaining is 0, DataReason.Unreadable, (Codec: CodecKind.Cbor, Trailing: reader.BytesRemaining)).Map(_ => value));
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
        => Try.lift(EncodedBytes () => new(Kind, this switch {
            Json { Info: var info } => JsonSerializer.SerializeToUtf8Bytes(value, info),
            MsgPack { Options: var options } => MessagePackSerializer.Serialize(value, options.IfNone(static () => StoreCodec.MessagePackOptions())),
            Cbor cbor => cbor.Encoded(value),
        }))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)), inner: error));

    public Fin<T> Decode(EncodedBytes bytes)
        => Fault.Unless(bytes.Kind == Kind, DataReason.Unreadable, (Codec: Kind, Bytes: bytes.Kind))
            .Bind(_ => Try.lift(Fin<T> () => this switch {
                Json { Info: var info } => Optional(JsonSerializer.Deserialize(bytes.Bytes.Span, info)).ToFin(Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T)))),
                MsgPack { Options: var options } => MessagePackSerializer.Deserialize<T>(bytes.Bytes.Span, options.IfNone(static () => StoreCodec.MessagePackOptions())),
                Cbor cbor => cbor.Decoded(bytes.Bytes),
            }).Run())
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T)), inner: error) : error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    private static readonly MessagePackFormatterFactory s_chain = MessagePackFormatterFactory.Combine(
        StoreFormatters.Instance,
        MessagePackFormatterFactory.Default.WithContractless());
    private static readonly MessagePackSerializerOptions s_messagePack = new(s_chain) { RejectTrailingData = true };

    public static JsonSerializerOptions JsonOptions(params ReadOnlySpan<IJsonTypeInfoResolver> resolvers)
        => new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = JsonTypeInfoResolver.Combine([LanguageExtJson.Instance, .. resolvers]).WithAddedModifier(static info => toSeq(info.Properties)
                .Filter(static property => property is { Set: null, AssociatedParameter: null })
                .Iter(property => info.Properties.Remove(property))),
            IncludeFields = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            Converters = { new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()) },
        }.ConfigureForNodaTime(DateTimeZoneProviders.Tzdb);

    public static MessagePackSerializerOptions MessagePackOptions(params ReadOnlySpan<MessagePackFormatterFactory> extra)
        => extra.IsEmpty ? s_messagePack : s_messagePack with { Resolver = new([.. extra, s_chain]) };

#if NET11_0_OR_GREATER
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => options.GetTypeInfo<T>();
#else
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => (JsonTypeInfo<T>)options.GetTypeInfo(typeof(T));
#endif

    internal static MethodInfo Family(Delegate family) => family.Method.GetGenericMethodDefinition();

    internal static TDelegate Closed<TDelegate>(MethodInfo family, Type[] arguments) where TDelegate : Delegate => family.MakeGenericMethod(arguments).CreateDelegate<TDelegate>();

    internal static Option<Type[]> KeyedBy(Type type)
        => toSeq(type.GetInterfaces())
            .Find(face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && face.GenericTypeArguments[0] == type
                && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
            .Map(static face => face.GenericTypeArguments);

    internal static TValue FromKey<TValue, TKey, TError>(TKey key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => (TValue.Validate(key, provider: null, out TValue? item), item) switch {
            (null, { } held) => held,
            (var refusal, _) => throw new FormatException($"{typeof(TValue)} refuses {key}: {refusal}"),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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

    private static JsonTypeInfo<Option<TItem>> Optional<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateValueInfo<Option<TItem>>(
            options,
            typeof(TItem).IsGenericType && typeof(TItem).GetGenericTypeDefinition() == typeof(Option<>) ? new NestedOptionJson<TItem>() : new OptionJson<TItem>());

    private static JsonTypeInfo<Seq<TItem>> Sequence<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<Seq<TItem>, TItem>(options, new(), toSeq);

    private static JsonTypeInfo<Lst<TItem>> Listed<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<Lst<TItem>, TItem>(options, new(), toList);

    private static JsonTypeInfo<Arr<TItem>> Arrayed<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<Arr<TItem>, TItem>(options, new(), toArray);

    private static JsonTypeInfo<Set<TItem>> Ordered<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<Set<TItem>, TItem>(options, new(), toSet);

    private static JsonTypeInfo<LanguageExt.HashSet<TItem>> Hashed<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<LanguageExt.HashSet<TItem>, TItem>(options, new(), toHashSet);

    private static JsonTypeInfo<Map<TKey, TValue>> Mapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
        => JsonMetadataServices.CreateImmutableDictionaryInfo<Map<TKey, TValue>, TKey, TValue>(
            options,
            new(),
            static entries => toMap(entries.Select(static entry => (entry.Key, entry.Value))));

    private static JsonTypeInfo<HashMap<TKey, TValue>> HashMapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
        => JsonMetadataServices.CreateImmutableDictionaryInfo<HashMap<TKey, TValue>, TKey, TValue>(
            options,
            new(),
            static entries => toHashMap(entries.Select(static entry => (entry.Key, entry.Value))));
}

file sealed class OptionJson<T> : JsonConverter<Option<T>> {
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? None : Optional(JsonSerializer.Deserialize<T>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize(writer, held, options), None: writer.WriteNullValue);
}

file sealed class NestedOptionJson<T> : JsonConverter<Option<T>> {
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? None : toSeq(JsonSerializer.Deserialize<T[]>(ref reader, options)).Head;

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize<T[]>(writer, [held], options), None: writer.WriteNullValue);
}

[MessagePackObject]
internal readonly record struct InstantSurrogate([property: Key(0)] long Ticks) : IMessagePackSurrogate<Instant, InstantSurrogate> {
    public InstantSurrogate ToSurrogate(Instant value) => new(value.ToUnixTimeTicks());

    public Instant ToTarget() => Instant.FromUnixTimeTicks(Ticks);
}

[MessagePackObject]
internal readonly record struct DurationSurrogate([property: Key(0)] long Ticks) : IMessagePackSurrogate<NodaTime.Duration, DurationSurrogate> {
    public DurationSurrogate ToSurrogate(NodaTime.Duration value) => new(value.BclCompatibleTicks);

    public NodaTime.Duration ToTarget() => NodaTime.Duration.FromTicks(Ticks);
}

[MessagePackObject]
internal readonly record struct LocalDateSurrogate([property: Key(0)] DateOnly Date) : IMessagePackSurrogate<LocalDate, LocalDateSurrogate> {
    public LocalDateSurrogate ToSurrogate(LocalDate value) => new(value.ToDateOnly());

    public LocalDate ToTarget() => LocalDate.FromDateOnly(Date);
}

[MessagePackObject]
internal readonly record struct OptionSurrogate<TItem>([property: Key(0)] TItem[] Items) : IMessagePackSurrogate<Option<TItem>, OptionSurrogate<TItem>> {
    public OptionSurrogate<TItem> ToSurrogate(Option<TItem> value) => new(value.Match<TItem[]>(Some: static item => [item], None: static () => []));

    public Option<TItem> ToTarget() => toSeq(Items).Head;
}

[MessagePackObject]
internal readonly record struct KeyedSurrogate<TValue, TKey, TError>([property: Key(0)] TKey Value) : IMessagePackSurrogate<TValue, KeyedSurrogate<TValue, TKey, TError>>
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError> {
    public KeyedSurrogate<TValue, TKey, TError> ToSurrogate(TValue value) => new(value.ToValue());

    public TValue ToTarget() => StoreCodec.FromKey<TValue, TKey, TError>(Value);
}

file sealed class StoreFormatters : MessagePackFormatterFactory {
    private static readonly HashMap<Type, Type> s_surrogates = HashMap(
        (typeof(Option<>), typeof(OptionSurrogate<>)),
        (typeof(ColumnRef<>), typeof(ColumnSurrogate<>)),
        (typeof(Filter<>), typeof(FilterSurrogate<>)));

    internal static StoreFormatters Instance { get; } = new();

    public override object? CreateFormatter<TWriteBuffer, TReadBuffer>(Type type)
        => (Some(type)
                    .Filter(static held => held.IsGenericType)
                    .Bind(static held => s_surrogates.Find(held.GetGenericTypeDefinition()).Map(surrogate => surrogate.MakeGenericType(held.GenericTypeArguments)))
                || StoreCodec.KeyedBy(type).Map(static arguments => typeof(KeyedSurrogate<,,>).MakeGenericType(arguments)))
            .Match(
                Some: surrogate => Activator.CreateInstance(typeof(SurrogateFormatter<,,,>).MakeGenericType(typeof(TWriteBuffer), typeof(TReadBuffer), type, surrogate)),
                None: static () => null);

    public override object? CreateFormatter(Type writeBufferType, Type readBufferType, Type valueType) => null;
}
