using System.Collections.Generic;
using System.Formats.Cbor;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using Rasm.Data.Records;
using SerializerFoundation;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
[UnionTag<EncodedBytes.Json>(0), UnionTag<EncodedBytes.MsgPack>(1), UnionTag<EncodedBytes.Cbor>(2)]
public closed record EncodedBytes(ReadOnlyMemory<byte> Bytes) {
    public sealed record Json(ReadOnlyMemory<byte> Bytes) : EncodedBytes(Bytes);

    public sealed record MsgPack(ReadOnlyMemory<byte> Bytes) : EncodedBytes(Bytes);

    public sealed record Cbor(ReadOnlyMemory<byte> Bytes) : EncodedBytes(Bytes);
}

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
            return Read(reader).Bind(value => Fault.Unless(reader.BytesRemaining is 0, DataReason.Unreadable, (Codec: GetType(), Trailing: reader.BytesRemaining)).Map(_ => value));
        }
    }

    public static implicit operator StoreCodec<T>(JsonTypeInfo<T> info) => new Json(info);

    public Fin<EncodedBytes> Encode(T value)
        => Try.lift(EncodedBytes () => this switch {
            Json { Info: var info } => new EncodedBytes.Json(JsonSerializer.SerializeToUtf8Bytes(value, info)),
            MsgPack { Options: var options } => new EncodedBytes.MsgPack(MessagePackSerializer.Serialize(value, options.IfNone(() => StoreCodec.MessagePackOptions()))),
            Cbor cbor => new EncodedBytes.Cbor(cbor.Encoded(value)),
        })
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Codec: GetType(), Value: typeof(T)), inner: error));

    public Fin<T> Decode(EncodedBytes bytes)
        => Try.lift(Fin<T> () => (this, bytes) switch {
            (Json { Info: var info }, EncodedBytes.Json { Bytes: var data }) => Optional(JsonSerializer.Deserialize(data.Span, info))
                .ToFin(Fault.Of(DataReason.Unreadable, (Codec: GetType(), Value: typeof(T)))),
            (MsgPack { Options: var options }, EncodedBytes.MsgPack { Bytes: var data })
                => MessagePackSerializer.Deserialize<T>(data.Span, options.IfNone(() => StoreCodec.MessagePackOptions())),
            (Cbor cbor, EncodedBytes.Cbor { Bytes: var data }) => cbor.Decoded(data),
            (Json, EncodedBytes.MsgPack or EncodedBytes.Cbor) or (MsgPack, EncodedBytes.Json or EncodedBytes.Cbor) or (Cbor, EncodedBytes.Json or EncodedBytes.MsgPack)
                => Fault.Of(DataReason.Unreadable, (Codec: GetType(), Bytes: bytes.GetType())),
        })
            .Run()
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Unreadable, (Codec: GetType(), Value: typeof(T)), inner: error) : error);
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

    internal static MethodInfo Family(Delegate family) => family.Method.GetGenericMethodDefinition();

    internal static TDelegate Closed<TDelegate>(MethodInfo family, Type[] arguments) where TDelegate : Delegate => family.MakeGenericMethod(arguments).CreateDelegate<TDelegate>();

    internal static Option<Type[]> KeyedBy(Type type)
        => toSeq(type.GetInterfaces())
            .Find(face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && face.GenericTypeArguments[0] == type
                && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
            .Map(static face => face.GenericTypeArguments);

    internal static TValue FromKey<TValue, TKey, TError>(TKey key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => (TValue.Validate(key, null, out TValue? item), item) switch {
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

    private static JsonTypeInfo Optional<TItem>(JsonSerializerOptions options)
        => typeof(TItem).IsGenericType && typeof(TItem).GetGenericTypeDefinition() == typeof(Option<>)
            ? throw new NotSupportedException($"{typeof(Option<TItem>)} nests an option, which one JSON null cannot tell apart")
            : JsonMetadataServices.CreateValueInfo<Option<TItem>>(options, new OptionJson<TItem>());

    private static JsonTypeInfo Sequence<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Seq<TItem>, TItem>(options, new(), toSeq);

    private static JsonTypeInfo Listed<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Lst<TItem>, TItem>(options, new(), toList);

    private static JsonTypeInfo Arrayed<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Arr<TItem>, TItem>(options, new(), toArray);

    private static JsonTypeInfo Ordered<TItem>(JsonSerializerOptions options) => JsonMetadataServices.CreateImmutableEnumerableInfo<Set<TItem>, TItem>(options, new(), toSet);

    private static JsonTypeInfo Hashed<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateImmutableEnumerableInfo<LanguageExt.HashSet<TItem>, TItem>(options, new(), toHashSet);

    private static JsonTypeInfo Mapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
        => JsonMetadataServices.CreateImmutableDictionaryInfo<Map<TKey, TValue>, TKey, TValue>(
            options,
            new(),
            static entries => toMap(entries.Select(static entry => (entry.Key, entry.Value))));

    private static JsonTypeInfo HashMapped<TKey, TValue>(JsonSerializerOptions options) where TKey : notnull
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

file sealed class StoreFormatters : MessagePackFormatterFactory {
    private static readonly HashMap<Type, MessagePackFormatterFactory> s_scalars = HashMap(
        (typeof(Instant), Converted<Instant, long>(static instant => instant.ToUnixTimeTicks(), Instant.FromUnixTimeTicks)),
        (typeof(NodaTime.Duration), Converted<NodaTime.Duration, long>(static duration => duration.BclCompatibleTicks, NodaTime.Duration.FromTicks)),
        (typeof(LocalDate), Converted<LocalDate, DateOnly>(static date => date.ToDateOnly(), LocalDate.FromDateOnly)));
    private static readonly MethodInfo s_keyed = StoreCodec.Family(Keyed<DataReason, string, ValidationError>);
    private static readonly MethodInfo s_valued = StoreCodec.Family(Valued<int>);
    private static readonly MethodInfo s_referenced = StoreCodec.Family(Referenced<string>);
    private static readonly MethodInfo s_column = StoreCodec.Family(Column<object>);
    private static readonly HashMap<Type, Func<Type[], MethodInfo>> s_families = HashMap<Type, Func<Type[], MethodInfo>>(
        (typeof(Option<>), static arguments => arguments[0].IsValueType ? s_valued : s_referenced),
        (typeof(ColumnRef<>), static _ => s_column));

    internal static StoreFormatters Instance { get; } = new();

    public override object? CreateFormatter<TWriteBuffer, TReadBuffer>(Type type)
        => ((type.IsGenericType
                    ? s_families.Find(type.GetGenericTypeDefinition())
                        .Map(family => StoreCodec.Closed<Func<MessagePackFormatterFactory>>(family(type.GenericTypeArguments), type.GenericTypeArguments)())
                    : s_scalars.Find(type))
                || StoreCodec.KeyedBy(type).Map(static arguments => StoreCodec.Closed<Func<MessagePackFormatterFactory>>(s_keyed, arguments)()))
            .Match(Some: factory => factory.CreateFormatter<TWriteBuffer, TReadBuffer>(type), None: static () => null);

    public override object? CreateFormatter(Type writeBufferType, Type readBufferType, Type valueType) => null;

    private static MessagePackFormatterFactory Converted<TValue, TWire>(Func<TValue, TWire> to, Func<TWire, TValue> from) => new ConvertedFormatterFactory<TValue, TWire>(to, from);

    private static MessagePackFormatterFactory Valued<TItem>() where TItem : struct
        => Converted<Option<TItem>, TItem?>(static option => option.ToNullable(), static value => Optional(value));

    private static MessagePackFormatterFactory Referenced<TItem>() where TItem : class
        => Converted<Option<TItem>, TItem?>(static option => option.ValueUnsafe(), static value => Optional(value));

    private static MessagePackFormatterFactory Column<TRow>() where TRow : class
        => Converted<ColumnRef<TRow>, string>(static column => column.MemberName, ColumnRef<TRow>.Named);

    private static MessagePackFormatterFactory Keyed<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => Converted<TValue, TKey>(static item => item.ToValue(), StoreCodec.FromKey<TValue, TKey, TError>);
}

file sealed class ConvertedFormatterFactory<T, TWire>(Func<T, TWire> to, Func<TWire, T> from) : MessagePackFormatterFactory {
    public override object? CreateFormatter<TWriteBuffer, TReadBuffer>(Type type)
        => type == typeof(T) ? new ConvertedFormatter<TWriteBuffer, TReadBuffer, T, TWire>(to, from) : null;

    public override object? CreateFormatter(Type writeBufferType, Type readBufferType, Type valueType) => null;
}

file sealed class ConvertedFormatter<TWriteBuffer, TReadBuffer, T, TWire>(Func<T, TWire> to, Func<TWire, T> from) : IMessagePackFormatter<TWriteBuffer, TReadBuffer, T?>
    where TWriteBuffer : struct, IWriteBuffer, allows ref struct
    where TReadBuffer : struct, IReadBuffer, allows ref struct {
    private IMessagePackFormatter<TWriteBuffer, TReadBuffer, TWire>? _wire;

    public void Initialize(MessagePackFormatterResolver resolver) => _wire = resolver.GetFormatter<TWriteBuffer, TReadBuffer, TWire>();

    public void Serialize(ref TWriteBuffer buffer, ref SerializeState state, T? value) {
        if (value is null) {
            buffer.WriteNil();
        } else {
            _wire!.Serialize(ref buffer, ref state, to(value));
        }
    }

    public void Deserialize(ref TReadBuffer buffer, ref DeserializeState state, ref T? value) {
        if (default(T) is null && buffer.TryReadNil()) {
            value = default;
        } else {
            TWire wire = default!;
            _wire!.Deserialize(ref buffer, ref state, ref wire);
            value = from(wire);
        }
    }
}
