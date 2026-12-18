using System.Buffers;
using System.Collections.Generic;
using System.Formats.Cbor;
using System.Globalization;
using System.IO.Pipelines;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Nerdbank.MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using NodaTime.Text;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.Utilities;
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

        private MessagePackSerializer Resolved(ITypeShape<T> shape) => Serializer.IfNone(() => StoreCodec.MessagePack(shape));

        internal byte[] Encoded(T value) {
            ITypeShape<T> shape = Shape;
            return Resolved(shape).Serialize(in value, shape, CancellationToken.None);
        }

        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> writer) {
            ITypeShape<T> shape = Shape;
            Resolved(shape).Serialize(writer, in value, shape, CancellationToken.None);
            return unit;
        }

        internal IO<LanguageExt.Unit> WritePipe(T value, PipeWriter writer)
            => IO.liftVAsync(async env => {
                ITypeShape<T> shape = Shape;
                await Resolved(shape).SerializeAsync(writer, value, shape, env.Token).ConfigureAwait(false);
                _ = await writer.FlushAsync(env.Token).ConfigureAwait(false);
                return unit;
            });

        internal Fin<T> Decoded(in ReadOnlySequence<byte> data) {
            MessagePackReader reader = new(in data);
            ITypeShape<T> shape = Shape;
            T? value = Resolved(shape).Deserialize(ref reader, shape, CancellationToken.None);
            return reader.End
                ? Required(value)
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: data.Length - reader.Consumed));
        }

        internal IO<T?> ReadPipe(PipeReader reader)
            => IO.liftVAsync(env => {
                ITypeShape<T> shape = Shape;
                return Resolved(shape).DeserializeAsync(reader, shape, env.Token);
            });
    }

    public sealed record Cbor(Func<CborWriter, T, LanguageExt.Unit> WriteItem, Func<CborReader, Fin<T>> ReadItem) : StoreCodec<T> {
        internal byte[] Encoded(T value) {
            CborWriter writer = new(CborConformanceMode.Canonical);
            _ = Write(writer, value);
            return writer.Encode();
        }

        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> writer) {
            CborWriter cbor = new(CborConformanceMode.Canonical);
            _ = WriteItem(cbor, value);
            int written = cbor.Encode(writer.GetSpan(cbor.BytesWritten));
            writer.Advance(written);
            return unit;
        }

        internal Fin<T> Decoded(ReadOnlyMemory<byte> data) {
            CborReader reader = new(data, CborConformanceMode.Canonical);
            return ReadItem(reader).Bind(value => reader.BytesRemaining is 0 && reader.CurrentDepth is 0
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

    public Fin<LanguageExt.Unit> Encode(T value, IBufferWriter<byte> writer) {
        return value is null
            ? Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)))
            : Try.lift(() => this switch {
                Json { Info: var info } => WriteJson(info),
                MsgPack pack => pack.WriteTo(value, writer),
                Cbor cbor => cbor.WriteTo(value, writer),
            })
                .Run()
                .MapFail(error => Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)), inner: error));

        LanguageExt.Unit WriteJson(JsonTypeInfo<T> info) {
            using Utf8JsonWriter json = new(writer);
            JsonSerializer.Serialize(json, value, info);
            json.Flush();
            return unit;
        }
    }

    public IO<LanguageExt.Unit> Write(T value, PipeWriter writer)
        => value is null
            ? IO.fail<LanguageExt.Unit>(Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T))))
            : this switch {
                MsgPack pack => pack.WritePipe(value, writer)
                    .MapFail(error => DataReason.IsCancelled(error) || error.HasException<IOException>()
                        ? error
                        : Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T)), inner: error)),
                Json or Cbor => IO.lift(Encode(value, writer))
                    .Bind(_ => IO.liftVAsync(async env => {
                        _ = await writer.FlushAsync(env.Token).ConfigureAwait(false);
                        return unit;
                    })),
            };

    public Fin<T> Decode(EncodedBytes bytes) => Decode(bytes.Kind, new ReadOnlySequence<byte>(bytes.Bytes));

    public Fin<T> Decode(CodecKind kind, in ReadOnlySequence<byte> bytes) {
        ReadOnlySequence<byte> data = bytes;
        return Fault.Unless(kind == Kind, DataReason.Unreadable, (Codec: Kind, Bytes: kind))
            .Bind(_ => Try.lift(Fin<T> () => this switch {
                Json { Info: var info } => ReadJson(in data, info),
                MsgPack pack => pack.Decoded(in data),
                Cbor cbor => cbor.Decoded(data.IsSingleSegment ? data.First : data.ToArray()),
            }).Run())
            .MapFail(error => error.IsExceptional ? Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T)), inner: error) : error);

        Fin<T> ReadJson(in ReadOnlySequence<byte> sequence, JsonTypeInfo<T> info) {
            if (sequence.IsSingleSegment)
                return Required(JsonSerializer.Deserialize(sequence.FirstSpan, info));

            Utf8JsonReader reader = new(sequence);
            T? value = JsonSerializer.Deserialize(ref reader, info);
            return !reader.Read()
                ? Required(value)
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: sequence.Length - reader.BytesConsumed));
        }
    }

    public IO<T> Read(CodecKind kind, PipeReader reader)
        => IO.lift(Fault.Unless(kind == Kind, DataReason.Unreadable, (Codec: Kind, Bytes: kind)))
            .Bind(_ => this switch {
                Json { Info: var info } => IO.liftVAsync(async env =>
                        await JsonSerializer.DeserializeAsync(reader.AsStream(leaveOpen: true), info, env.Token).ConfigureAwait(false))
                    .Bind(value => IO.lift(Required(value))),
                MsgPack pack => pack.ReadPipe(reader).Bind(value => IO.lift(Required(value))),
                Cbor => IO.liftVAsync(async env => {
                    while (true) {
                        ReadResult result = await reader.ReadAsync(env.Token).ConfigureAwait(false);
                        if (result.IsCompleted) {
                            Fin<T> decoded = Decode(kind, result.Buffer);
                            reader.AdvanceTo(result.Buffer.End);
                            return decoded.ThrowIfFail();
                        }

                        reader.AdvanceTo(result.Buffer.Start, result.Buffer.End);
                    }
                }),
            })
            .MapFail(error => error is Fault<DataReason>
                || DataReason.IsCancelled(error)
                || (error.HasException<IOException>() && !error.HasException<EndOfStreamException>())
                ? error
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T)), inner: error));

    internal Fin<T> Required(T? value) => Optional(value).ToFin(Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    internal static ImmutableArray<IMessagePackConverterFactory> BuiltInFactories { get; } = [CollectionConverterFactory.Instance, KeyedConverterFactory.Instance];

    private static readonly MessagePackSerializer s_messagePack = new() { ConverterFactories = BuiltInFactories };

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
            ? s_messagePack
            : s_messagePack with { ConverterFactories = [.. extra, .. BuiltInFactories] };

    public static IMessagePackConverterFactory Keyed<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
        where TKey : notnull
        where TError : class, IValidationError<TError>
        => new ExplicitKeyedConverterFactory<TValue, TKey, TError>();

#if NET11_0_OR_GREATER
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => options.GetTypeInfo<T>();
#else
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => (JsonTypeInfo<T>)options.GetTypeInfo(typeof(T));
#endif

    internal static MethodInfo Family(Delegate family) => family.Method.GetGenericMethodDefinition();

    internal static TDelegate Closed<TDelegate>(MethodInfo family, Type[] arguments) where TDelegate : Delegate => family.MakeGenericMethod(arguments).CreateDelegate<TDelegate>();

    internal static Option<Type[]> KeyedBy(Type type) {
        Seq<Type[]> factories = toSeq(type.GetInterfaces())
            .Filter(face => face.IsGenericType
                && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>)
                && face.GenericTypeArguments[0] == type
                && !face.GenericTypeArguments[1].IsByRefLike
                && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
            .Map(static face => face.GenericTypeArguments)
            .Strict();
        if (factories.IsEmpty)
            return None;

        Option<Type[]> declared = toSeq(type.GetCustomAttributes<ObjectFactoryAttribute>(inherit: false))
            .Filter(static attribute => !attribute.Type.IsByRefLike && attribute.UseForSerialization is not SerializationFrameworks.None)
            .Choose(attribute => factories.Find(arguments => arguments[1] == attribute.Type))
            .Head;
        Option<Type[]> keyed = toSeq(type.GetInterfaces())
            .Filter(static face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IKeyedObject<>) && !face.GenericTypeArguments[0].IsByRefLike)
            .Choose(face => factories.Find(arguments => arguments[1] == face.GenericTypeArguments[0]))
            .Head;
        return declared || keyed || factories.Head;
    }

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

file delegate TCollection SpanBuilder<TItem, out TCollection>(ReadOnlySpan<TItem> items);

file static class CollectionIo {
    internal static ITypeShape<T> ShapeFor<T>(ITypeShapeProvider provider) => provider.GetTypeShape<T>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<T>();

    internal static TCollection ReadArray<TItem, TCollection>(
        ref MessagePackReader reader,
        SerializationContext context,
        MessagePackConverter<TItem?> elementConverter,
        TCollection empty,
        SpanBuilder<TItem?, TCollection> build) {
        if (reader.TryReadNil())
            return empty;

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        if (count is 0)
            return empty;

        int maxPrealloc = context.Security.MaxCollectionPreallocation;
        if (count <= maxPrealloc) {
            TItem?[] rented = ArrayPool<TItem?>.Shared.Rent(count);
            try {
                for (int i = 0; i < count; i++) {
                    context.CancellationToken.ThrowIfCancellationRequested();
                    rented[i] = elementConverter.Read(ref reader, context);
                }

                return build(rented.AsSpan(0, count));
            } finally {
                ArrayPool<TItem?>.Shared.Return(rented, RuntimeHelpers.IsReferenceOrContainsReferences<TItem?>());
            }
        }

        List<TItem?> items = new(maxPrealloc);
        for (int i = 0; i < count; i++) {
            context.CancellationToken.ThrowIfCancellationRequested();
            items.Add(elementConverter.Read(ref reader, context));
        }

        return build(CollectionsMarshal.AsSpan(items));
    }

    internal static TMap ReadMap<TKey, TValue, TMap>(
        ref MessagePackReader reader,
        SerializationContext context,
        MessagePackConverter<TKey> keyConverter,
        MessagePackConverter<TValue?> valueConverter,
        TMap empty,
        SpanBuilder<(TKey, TValue?), TMap> build) {
        if (reader.TryReadNil())
            return empty;

        context.DepthStep();
        int count = reader.ReadMapHeader();
        if (count is 0)
            return empty;

        int maxPrealloc = context.Security.MaxCollectionPreallocation;
        if (count <= maxPrealloc) {
            (TKey, TValue?)[] rented = ArrayPool<(TKey, TValue?)>.Shared.Rent(count);
            try {
                for (int i = 0; i < count; i++) {
                    context.CancellationToken.ThrowIfCancellationRequested();
                    TKey key = keyConverter.Read(ref reader, context) is { } held
                        ? held
                        : throw new FormatException($"Map key {typeof(TKey).Name} received nil");
                    rented[i] = (key, valueConverter.Read(ref reader, context));
                }

                return build(rented.AsSpan(0, count));
            } finally {
                ArrayPool<(TKey, TValue?)>.Shared.Return(rented, RuntimeHelpers.IsReferenceOrContainsReferences<(TKey, TValue?)>());
            }
        }

        List<(TKey, TValue?)> items = new(maxPrealloc);
        for (int i = 0; i < count; i++) {
            context.CancellationToken.ThrowIfCancellationRequested();
            TKey key = keyConverter.Read(ref reader, context) is { } held
                ? held
                : throw new FormatException($"Map key {typeof(TKey).Name} received nil");
            items.Add((key, valueConverter.Read(ref reader, context)));
        }

        return build(CollectionsMarshal.AsSpan(items));
    }
}

file sealed class CollectionConverterFactory : IMessagePackConverterFactory {
    private static readonly FrozenDictionary<Type, MethodInfo> s_families = new Dictionary<Type, MethodInfo> {
        [typeof(Option<>)] = StoreCodec.Family(CreateOption<object>),
        [typeof(Seq<>)] = StoreCodec.Family(CreateSeq<object>),
        [typeof(Lst<>)] = StoreCodec.Family(CreateLst<object>),
        [typeof(Arr<>)] = StoreCodec.Family(CreateArr<object>),
        [typeof(Set<>)] = StoreCodec.Family(CreateSet<object>),
        [typeof(LanguageExt.HashSet<>)] = StoreCodec.Family(CreateHashSet<object>),
        [typeof(Map<,>)] = StoreCodec.Family(CreateMap<object, object>),
        [typeof(HashMap<,>)] = StoreCodec.Family(CreateHashMap<object, object>),
    }.ToFrozenDictionary();

    internal static CollectionConverterFactory Instance { get; } = new();

    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context)
        => type.IsGenericType && s_families.TryGetValue(type.GetGenericTypeDefinition(), out MethodInfo? family)
            ? StoreCodec.Closed<Func<ITypeShapeProvider, ConverterContext, MessagePackConverter>>(family, type.GenericTypeArguments)(
                context.TypeShapeProvider ?? StoreCodec.Shapes,
                context)
            : null;

    private static MessagePackConverter CreateOption<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T> shape = CollectionIo.ShapeFor<T>(provider);
        return new OptionConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateSeq<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T?> shape = CollectionIo.ShapeFor<T?>(provider);
        return new SeqConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateLst<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T?> shape = CollectionIo.ShapeFor<T?>(provider);
        return new LstConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateArr<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T?> shape = CollectionIo.ShapeFor<T?>(provider);
        return new ArrConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateSet<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T?> shape = CollectionIo.ShapeFor<T?>(provider);
        return new SetConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateHashSet<T>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<T?> shape = CollectionIo.ShapeFor<T?>(provider);
        return new HashSetConverter<T>(context.GetConverter(shape), shape);
    }

    private static MessagePackConverter CreateMap<TKey, TValue>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<TKey> keyShape = CollectionIo.ShapeFor<TKey>(provider);
        ITypeShape<TValue?> valueShape = CollectionIo.ShapeFor<TValue?>(provider);
        return new MapConverter<TKey, TValue>(context.GetConverter(keyShape), context.GetConverter(valueShape), valueShape);
    }

    private static MessagePackConverter CreateHashMap<TKey, TValue>(ITypeShapeProvider provider, ConverterContext context) {
        ITypeShape<TKey> keyShape = CollectionIo.ShapeFor<TKey>(provider);
        ITypeShape<TValue?> valueShape = CollectionIo.ShapeFor<TValue?>(provider);
        return new HashMapConverter<TKey, TValue>(context.GetConverter(keyShape), context.GetConverter(valueShape), valueShape);
    }
}

file sealed class OptionConverter<T>(MessagePackConverter<T> elementConverter, ITypeShape<T> elementShape) : MessagePackConverter<Option<T>> {
    public override Option<T> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return None;

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count switch {
            0 => None,
            1 => elementConverter.Read(ref reader, context) is { } item
                ? Some(item)
                : throw new FormatException($"Option<{typeof(T).Name}> received null element"),
            _ => throw new FormatException(string.Create(CultureInfo.InvariantCulture, $"Option<{typeof(T).Name}> expects 0 or 1 element, got {count}")),
        };
    }

    public override void Write(ref MessagePackWriter writer, in Option<T> value, SerializationContext context) {
        if (value.IsNone) {
            writer.WriteArrayHeader(0);
            return;
        }

        context.DepthStep();
        writer.WriteArrayHeader(1);
        T? item = value.ValueUnsafe();
        elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() {
            ["type"] = "array",
            ["items"] = context.GetJsonSchema(elementShape),
            ["minItems"] = 0,
            ["maxItems"] = 1,
        };
}

file sealed class SeqConverter<T>(MessagePackConverter<T?> elementConverter, ITypeShape<T?> elementShape) : MessagePackConverter<Seq<T?>> {
    public override Seq<T?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadArray<T, Seq<T?>>(ref reader, context, elementConverter, Seq<T?>.Empty, LanguageExt.Seq.createRange);

    public override void Write(ref MessagePackWriter writer, in Seq<T?> value, SerializationContext context) {
        context.DepthStep();
        ReadOnlySpan<T?> items = value.AsSpan();
        writer.WriteArrayHeader(items.Length);
        for (int i = 0; i < items.Length; i++)
            elementConverter.Write(ref writer, in items[i], context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class LstConverter<T>(MessagePackConverter<T?> elementConverter, ITypeShape<T?> elementShape) : MessagePackConverter<Lst<T?>> {
    public override Lst<T?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadArray<T, Lst<T?>>(ref reader, context, elementConverter, Lst<T?>.Empty, LanguageExt.List.createRange);

    public override void Write(ref MessagePackWriter writer, in Lst<T?> value, SerializationContext context) {
        context.DepthStep();
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class ArrConverter<T>(MessagePackConverter<T?> elementConverter, ITypeShape<T?> elementShape) : MessagePackConverter<Arr<T?>> {
    public override Arr<T?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadArray<T, Arr<T?>>(ref reader, context, elementConverter, Arr<T?>.Empty, LanguageExt.Arr.create);

    public override void Write(ref MessagePackWriter writer, in Arr<T?> value, SerializationContext context) {
        context.DepthStep();
        ReadOnlySpan<T?> items = value.AsSpan();
        writer.WriteArrayHeader(items.Length);
        for (int i = 0; i < items.Length; i++)
            elementConverter.Write(ref writer, in items[i], context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class SetConverter<T>(MessagePackConverter<T?> elementConverter, ITypeShape<T?> elementShape) : MessagePackConverter<Set<T?>> {
    public override Set<T?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadArray<T, Set<T?>>(ref reader, context, elementConverter, Set<T?>.Empty, LanguageExt.Set.createRange);

    public override void Write(ref MessagePackWriter writer, in Set<T?> value, SerializationContext context) {
        context.DepthStep();
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class HashSetConverter<T>(MessagePackConverter<T?> elementConverter, ITypeShape<T?> elementShape) : MessagePackConverter<LanguageExt.HashSet<T?>> {
    public override LanguageExt.HashSet<T?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadArray<T, LanguageExt.HashSet<T?>>(ref reader, context, elementConverter, LanguageExt.HashSet<T?>.Empty, LanguageExt.HashSet.createRange);

    public override void Write(ref MessagePackWriter writer, in LanguageExt.HashSet<T?> value, SerializationContext context) {
        context.DepthStep();
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class MapConverter<TKey, TValue>(
    MessagePackConverter<TKey> keyConverter,
    MessagePackConverter<TValue?> valueConverter,
    ITypeShape<TValue?> valueShape) : MessagePackConverter<Map<TKey, TValue?>> {
    public override Map<TKey, TValue?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadMap<TKey, TValue, Map<TKey, TValue?>>(ref reader, context, keyConverter, valueConverter, Map<TKey, TValue?>.Empty, LanguageExt.Map.createRange);

    public override void Write(ref MessagePackWriter writer, in Map<TKey, TValue?> value, SerializationContext context) {
        context.DepthStep();
        writer.WriteMapHeader(value.Count);
        foreach ((TKey key, TValue? item) in value) {
            TKey? held = key;
            keyConverter.Write(ref writer, in held, context);
            valueConverter.Write(ref writer, in item, context);
        }
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "object", ["additionalProperties"] = context.GetJsonSchema(valueShape) };
}

file sealed class HashMapConverter<TKey, TValue>(
    MessagePackConverter<TKey> keyConverter,
    MessagePackConverter<TValue?> valueConverter,
    ITypeShape<TValue?> valueShape) : MessagePackConverter<HashMap<TKey, TValue?>> {
    public override HashMap<TKey, TValue?> Read(ref MessagePackReader reader, SerializationContext context)
        => CollectionIo.ReadMap<TKey, TValue, HashMap<TKey, TValue?>>(ref reader, context, keyConverter, valueConverter, HashMap<TKey, TValue?>.Empty, LanguageExt.HashMap.createRange);

    public override void Write(ref MessagePackWriter writer, in HashMap<TKey, TValue?> value, SerializationContext context) {
        context.DepthStep();
        writer.WriteMapHeader(value.Count);
        foreach ((TKey key, TValue? item) in value) {
            TKey? held = key;
            keyConverter.Write(ref writer, in held, context);
            valueConverter.Write(ref writer, in item, context);
        }
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "object", ["additionalProperties"] = context.GetJsonSchema(valueShape) };
}

file sealed class KeyedConverter<TValue, TKey, TError>(MessagePackConverter<TKey> keyConverter, ITypeShape<TKey> keyShape) : MessagePackConverter<TValue>
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
    where TKey : notnull
    where TError : class, IValidationError<TError> {
    public override TValue? Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return typeof(TValue).IsValueType ? throw new FormatException($"{typeof(TValue).Name} received nil") : default;

        context.DepthStep();
        return keyConverter.Read(ref reader, context) is { } key
            ? StoreCodec.FromKey<TValue, TKey, TError>(key)
            : typeof(TValue).IsValueType ? throw new FormatException($"{typeof(TValue).Name} received nil") : default;
    }

    public override void Write(ref MessagePackWriter writer, in TValue? value, SerializationContext context) {
        if (value is null) {
            writer.WriteNil();
            return;
        }

        context.DepthStep();
        TKey? key = value.ToValue();
        keyConverter.Write(ref writer, in key, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape) => context.GetJsonSchema(keyShape);
}

file sealed class KeyedConverterFactory : IMessagePackConverterFactory {
    private static readonly MethodInfo s_key = StoreCodec.Family(CreateKeyed<Revision, string, Fault<DataReason>>);

    internal static KeyedConverterFactory Instance { get; } = new();

    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context) {
        if (shape is null or ISurrogateTypeShape)
            return null;

        ITypeShapeProvider provider = context.TypeShapeProvider ?? StoreCodec.Shapes;
        ConverterContext current = context;
        return StoreCodec.KeyedBy(type)
            .Map(arguments => StoreCodec.Closed<Func<ITypeShapeProvider, ConverterContext, MessagePackConverter>>(s_key, arguments)(provider, current))
            .ValueUnsafe();
    }

    private static MessagePackConverter CreateKeyed<TValue, TKey, TError>(ITypeShapeProvider provider, ConverterContext context)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
        where TKey : notnull
        where TError : class, IValidationError<TError> {
        ITypeShape<TKey> keyShape = CollectionIo.ShapeFor<TKey>(provider);
        return new KeyedConverter<TValue, TKey, TError>(context.GetConverter(keyShape), keyShape);
    }
}

file sealed class ExplicitKeyedConverterFactory<TValue, TKey, TError> : IMessagePackConverterFactory
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
    where TKey : notnull
    where TError : class, IValidationError<TError> {
    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context) {
        if (type != typeof(TValue))
            return null;

        ITypeShape<TKey> keyShape = CollectionIo.ShapeFor<TKey>(context.TypeShapeProvider ?? StoreCodec.Shapes);
        return new KeyedConverter<TValue, TKey, TError>(context.GetConverter(keyShape), keyShape);
    }
}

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
