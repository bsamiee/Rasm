using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Formats.Cbor;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using NodaTime.Text;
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

    public sealed record Cbor(Func<CborWriter, T, Unit> Write, Func<CborReader, Fin<T>> Read) : StoreCodec<T>;

    public static implicit operator StoreCodec<T>(JsonTypeInfo<T> info) => new Json(info);

    public Fin<EncodedBytes> Encode(T value)
        => Try.lift(EncodedBytes () => this switch {
            Json { Info: var info } => new EncodedBytes.Json(JsonSerializer.SerializeToUtf8Bytes(value, info)),
            MsgPack { Options: var options } => new EncodedBytes.MsgPack(MessagePackSerializer.Serialize(value, options.IfNone(() => StoreCodec.MessagePackOptions()))),
            Cbor { Write: var write } => new EncodedBytes.Cbor(map(
                (Writer: new CborWriter(new CborWriterOptions { ConformanceMode = CborConformanceMode.Canonical }), Value: value),
                (writer, held) => write(writer, held).Return(writer.Encode))),
        })
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Codec: GetType(), Value: typeof(T)), inner: error));

    public Fin<T> Decode(EncodedBytes bytes)
        => Try.lift(Fin<T> () => (this, bytes) switch {
            (Json { Info: var info }, EncodedBytes.Json { Bytes: var data }) => Optional(JsonSerializer.Deserialize(data.Span, info))
                .ToFin(Fault.Of(DataReason.Unreadable, (Codec: GetType(), Value: typeof(T)))),
            (MsgPack { Options: var options }, EncodedBytes.MsgPack { Bytes: var data }) => MessagePackSerializer.Deserialize<T>(data.Span, options.IfNone(() => StoreCodec.MessagePackOptions())),
            (Cbor { Read: var read }, EncodedBytes.Cbor { Bytes: var data }) => map(
                (Reader: new CborReader(data, new CborReaderOptions { ConformanceMode = CborConformanceMode.Canonical }), Read: read),
                (reader, decode) => from value in decode(reader)
                                    from _ in guard<Error>(reader.BytesRemaining is 0, () => Fault.Of(DataReason.Unreadable, (Codec: GetType(), Trailing: reader.BytesRemaining)))
                                    select value),
            (Json, EncodedBytes.MsgPack or EncodedBytes.Cbor) or (MsgPack, EncodedBytes.Json or EncodedBytes.Cbor) or (Cbor, EncodedBytes.Json or EncodedBytes.MsgPack)
                => Fault.Of(DataReason.Unreadable, (Codec: GetType(), Bytes: bytes.GetType())),
        })
            .Run()
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Unreadable, (Codec: GetType(), Value: typeof(T)), inner: error) : error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    private static readonly MessagePackFormatterFactory s_chain = MessagePackFormatterFactory.Combine(StoreFormatters.Instance, MessagePackFormatterFactory.Default.WithContractless());
    private static readonly MessagePackSerializerOptions s_messagePack = new(s_chain);

    private static readonly HashMap<Type, MethodInfo> s_collections = HashMap(
        (typeof(Seq<>), Family(Sequenced<object>)),
        (typeof(Lst<>), Family(Listed<object>)),
        (typeof(Arr<>), Family(Arrayed<object>)),
        (typeof(Set<>), Family(Ordered<object>)),
        (typeof(LanguageExt.HashSet<>), Family(Hashed<object>)),
        (typeof(Map<,>), Family(Mapped<object, object>)),
        (typeof(HashMap<,>), Family(HashMapped<object, object>)));

    public static JsonSerializerOptions JsonOptions(params ReadOnlySpan<IJsonTypeInfoResolver> resolvers)
        => new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = JsonTypeInfoResolver.Combine([.. resolvers, new DefaultJsonTypeInfoResolver()]).WithAddedModifier(static info => toSeq(info.Properties)
                .Filter(static property => property.Set is null && property.AssociatedParameter is null)
                .Strict()
                .Iter(property => info.Properties.Remove(property))),
            IncludeFields = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            Converters = {
                new JsonStringEnumConverter(),
                new ThinktectureJsonConverterFactory(),
                new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()),
                new LanguageExtJson(),
            },
        }.ConfigureForNodaTime(DateTimeZoneProviders.Tzdb);

    public static MessagePackSerializerOptions MessagePackOptions(params ReadOnlySpan<MessagePackFormatterFactory> extra)
        => extra.IsEmpty ? s_messagePack : new(MessagePackFormatterFactory.Combine([.. extra, s_chain]));

    internal static Option<(Type Wire, object To, object From)> Collection(Type type)
        => type.IsGenericType ? s_collections.Find(type.GetGenericTypeDefinition()).Map(family => Closed(family, type.GenericTypeArguments)) : None;

    internal static (Type Wire, object To, object From) Closed(MethodInfo family, Type[] arguments)
        => family.MakeGenericMethod(arguments).CreateDelegate<Func<(Type Wire, object To, object From)>>()();

    internal static MethodInfo Family(Func<(Type Wire, object To, object From)> family) => family.Method.GetGenericMethodDefinition();

    internal static (Type Wire, object To, object From) Converted<TValue, TWire>(Func<TValue, TWire> to, Func<TWire, TValue> from) => (typeof(TWire), to, from);

    private static (Type Wire, object To, object From) Sequenced<TItem>() => Converted<Seq<TItem>, TItem[]>(static items => [.. items], static items => toSeq(items));

    private static (Type Wire, object To, object From) Listed<TItem>() => Converted<Lst<TItem>, TItem[]>(static items => [.. items], static items => toList(items));

    private static (Type Wire, object To, object From) Arrayed<TItem>() => Converted<Arr<TItem>, TItem[]>(static items => [.. items], static items => toArray(items));

    private static (Type Wire, object To, object From) Ordered<TItem>() => Converted<Set<TItem>, TItem[]>(static items => [.. items], static items => toSet(items));

    private static (Type Wire, object To, object From) Hashed<TItem>()
        => Converted<LanguageExt.HashSet<TItem>, TItem[]>(static items => [.. items], static items => toHashSet(items));

    private static (Type Wire, object To, object From) Mapped<TKey, TValue>()
        => Converted<Map<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>(static map => map, static entries => toMap(entries.Select(static entry => (entry.Key, entry.Value))));

    private static (Type Wire, object To, object From) HashMapped<TKey, TValue>()
        => Converted<HashMap<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>(static map => map, static entries => toHashMap(entries.Select(static entry => (entry.Key, entry.Value))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

file sealed class LanguageExtJson : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert)
        => typeToConvert.IsGenericType && (typeToConvert.GetGenericTypeDefinition() == typeof(Option<>) || StoreCodec.Collection(typeToConvert).IsSome);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)(typeToConvert.GetGenericTypeDefinition() == typeof(Option<>), typeToConvert.GenericTypeArguments) switch {
            (true, [{ IsGenericType: true } inner]) when inner.GetGenericTypeDefinition() == typeof(Option<>)
                => throw new NotSupportedException($"{typeToConvert} nests an option, which one JSON null cannot tell apart"),
            (true, var item) => Activator.CreateInstance(typeof(OptionJson<>).MakeGenericType(item)),
            (false, _) => StoreCodec.Collection(typeToConvert)
                .Map(conversion => Activator.CreateInstance(typeof(ConvertedJson<,>).MakeGenericType(typeToConvert, conversion.Wire), conversion.To, conversion.From))
                .IfNone(() => throw new NotSupportedException($"{typeToConvert} holds no LanguageExt collection")),
        };
}

file sealed class OptionJson<T> : JsonConverter<Option<T>> {
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? None : Optional(JsonSerializer.Deserialize<T>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize(writer, held, options), None: writer.WriteNullValue);
}

file sealed class ConvertedJson<T, TWire>(Func<T, TWire> to, Func<TWire, T> from) : JsonConverter<T> {
    public override T? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<TWire>(ref reader, options) is { } wire ? from(wire) : default;

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, to(value), options);
}

file sealed class StoreFormatters : GenericFormatterFactoryBase {
    private static readonly HashMap<Type, (Type Wire, object To, object From)> s_scalars = HashMap(
        (typeof(Instant), StoreCodec.Converted<Instant, long>(static instant => instant.ToUnixTimeTicks(), Instant.FromUnixTimeTicks)),
        (typeof(NodaTime.Duration), StoreCodec.Converted<NodaTime.Duration, long>(static duration => duration.BclCompatibleTicks, NodaTime.Duration.FromTicks)),
        (typeof(LocalDate), StoreCodec.Converted<LocalDate, string>(static date => LocalDatePattern.Iso.Format(date), static text => LocalDatePattern.Iso.Parse(text).Value)));
    private static readonly MethodInfo s_keyed = StoreCodec.Family(Keyed<DataReason, string, ValidationError>);
    private static readonly MethodInfo s_column = StoreCodec.Family(Column<object>);

    internal static StoreFormatters Instance { get; } = new();

    [return: DynamicallyAccessedMembers(DynamicallyAccessedMemberTypes.PublicConstructors)]
    protected override Type? GetOpenFactoryType(Type type, out Type[] typeArguments, out object?[]? constructorArguments) {
        Option<(Type Wire, object To, object From)> conversion = StoreCodec.Collection(type)
            || s_scalars.Find(type)
            || toSeq(type.GetInterfaces())
                .Find(face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && face.GenericTypeArguments[0] == type
                    && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
                .Map(static face => StoreCodec.Closed(s_keyed, face.GenericTypeArguments))
            || (type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ColumnRef<>) ? Some(StoreCodec.Closed(s_column, type.GenericTypeArguments)) : None);
        (Type? open, typeArguments, constructorArguments) = (type.IsGenericType && type.GetGenericTypeDefinition() == typeof(Option<>)
                ? Some<(Type? Open, Type[] Arguments, object?[]? Constructor)>((typeof(OptionFormatterFactory<>), type.GenericTypeArguments, null))
                : conversion.Map<(Type? Open, Type[] Arguments, object?[]? Constructor)>(held => (typeof(ConvertedFormatterFactory<,>), [type, held.Wire], [held.To, held.From])))
            .IfNone((null, [], null));
        return open;
    }

    private static (Type Wire, object To, object From) Keyed<T, TKey, TError>()
        where T : IObjectFactory<T, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => StoreCodec.Converted<T, TKey>(static item => item.ToValue(), static key => (T.Validate(key, null, out T? item), item) switch {
            (null, { } held) => held,
            (var refusal, _) => throw new MessagePackSerializationException($"{refusal}"),
        });

    private static (Type Wire, object To, object From) Column<TRow>() where TRow : class
        => StoreCodec.Converted<ColumnRef<TRow>, string>(static column => column.MemberName, ColumnRef<TRow>.Named);
}

file sealed class ConvertedFormatterFactory<T, TWire>(Func<T, TWire> to, Func<TWire, T> from) : MessagePackFormatterFactory {
    public override object? CreateFormatter<TWriteBuffer, TReadBuffer>(Type type) => type == typeof(T) ? new ConvertedFormatter<TWriteBuffer, TReadBuffer, T, TWire>(to, from) : null;

    public override object? CreateFormatter(Type writeBufferType, Type readBufferType, Type valueType)
        => valueType == typeof(T) ? Activator.CreateInstance(typeof(ConvertedFormatter<,,,>).MakeGenericType(writeBufferType, readBufferType, typeof(T), typeof(TWire)), to, from) : null;
}

file sealed class ConvertedFormatter<TWriteBuffer, TReadBuffer, T, TWire>(Func<T, TWire> to, Func<TWire, T> from) : IMessagePackFormatter<TWriteBuffer, TReadBuffer, T>
    where TWriteBuffer : struct, IWriteBuffer, allows ref struct
    where TReadBuffer : struct, IReadBuffer, allows ref struct {
    private IMessagePackFormatter<TWriteBuffer, TReadBuffer, TWire>? _wire;

    public void Initialize(MessagePackFormatterResolver resolver) => _wire = resolver.GetFormatter<TWriteBuffer, TReadBuffer, TWire>();

    public void Serialize(ref TWriteBuffer buffer, ref SerializeState state, T value) => _wire!.Serialize(ref buffer, ref state, to(value));

    public void Deserialize(ref TReadBuffer buffer, ref DeserializeState state, ref T value) {
        TWire wire = default!;
        _wire!.Deserialize(ref buffer, ref state, ref wire);
        value = from(wire);
    }
}

file sealed class OptionFormatterFactory<T> : MessagePackFormatterFactory {
    public override object? CreateFormatter<TWriteBuffer, TReadBuffer>(Type type) => type == typeof(Option<T>) ? new OptionFormatter<TWriteBuffer, TReadBuffer, T>() : null;

    public override object? CreateFormatter(Type writeBufferType, Type readBufferType, Type valueType)
        => valueType == typeof(Option<T>) ? Activator.CreateInstance(typeof(OptionFormatter<,,>).MakeGenericType(writeBufferType, readBufferType, typeof(T))) : null;
}

file sealed class OptionFormatter<TWriteBuffer, TReadBuffer, T> : IMessagePackFormatter<TWriteBuffer, TReadBuffer, Option<T>>
    where TWriteBuffer : struct, IWriteBuffer, allows ref struct
    where TReadBuffer : struct, IReadBuffer, allows ref struct {
    private IMessagePackFormatter<TWriteBuffer, TReadBuffer, T>? _value;

    public void Initialize(MessagePackFormatterResolver resolver) => _value = resolver.GetFormatter<TWriteBuffer, TReadBuffer, T>();

    public void Serialize(ref TWriteBuffer buffer, ref SerializeState state, Option<T> value) {
        if (value.IsSome) {
            _value!.Serialize(ref buffer, ref state, (T)value);
        } else {
            buffer.WriteNil();
        }
    }

    public void Deserialize(ref TReadBuffer buffer, ref DeserializeState state, ref Option<T> value) {
        T held = default!;
        if (buffer.TryReadNil()) {
            value = None;
        } else {
            _value!.Deserialize(ref buffer, ref state, ref held);
            value = Some(held);
        }
    }
}
