using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Formats.Cbor;
using System.Globalization;
using System.IO.Hashing;
using System.IO.Pipelines;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Nerdbank.MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using NodaTime.Text;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.Utilities;
using Rasm.Traversals;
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

public sealed record EncodedBytes(CodecKind Kind, ReadOnlyMemory<byte> Bytes) {
    public bool Equals([NotNullWhen(true)] EncodedBytes? other) => other is not null && Kind == other.Kind && Bytes.Span.SequenceEqual(other.Bytes.Span);

    public override int GetHashCode() => HashCode.Combine(Kind, XxHash3.HashToUInt64(Bytes.Span));
}

public closed record StoreCodec<T> {
    public sealed record Json(JsonTypeInfo<T> Info) : StoreCodec<T> {
        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> writer) {
            using Stream stream = writer.AsStream();
            JsonSerializer.Serialize(stream, value, Info);
            return unit;
        }

        internal Fin<T> Decoded(ReadOnlySequence<byte> data) => Required(data.IsSingleSegment ? JsonSerializer.Deserialize(data.FirstSpan, Info) : Streamed(data));

        internal async ValueTask<Fin<T>> ReadAsync(PipeReader reader, CancellationToken token)
            => Required(await JsonSerializer.DeserializeAsync(reader, Info, token).ConfigureAwait(false));

        private T? Streamed(ReadOnlySequence<byte> data) {
            using Stream stream = data.AsStream();
            return JsonSerializer.Deserialize(stream, Info);
        }
    }

    public sealed record MsgPack(Option<MessagePackSerializer> Serializer = default, Option<ITypeShapeProvider> Shapes = default) : StoreCodec<T> {
        private static readonly Lazy<ITypeShape<T>> s_shape = new(static () => TypeShapeResolver.ResolveDynamic<T>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<T>());

        private ITypeShape<T> Shape => Shapes.Match(Some: static provider => provider.GetTypeShapeOrThrow<T>(), None: static () => s_shape.Value);

        private MessagePackSerializer Resolved => Serializer.IfNone(static () => StoreCodec.MessagePack());

        internal byte[] Encoded(T value) => Resolved.Serialize(in value, Shape, Resolved.StartingContext.CancellationToken);

        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> writer) {
            Resolved.Serialize(writer, in value, Shape, Resolved.StartingContext.CancellationToken);
            return unit;
        }

        internal ValueTask WriteAsync(T value, PipeWriter writer, CancellationToken token) => Resolved.SerializeAsync(writer, value, Shape, token);

        internal Fin<T> Decoded(in ReadOnlySequence<byte> data) {
            MessagePackReader reader = new(in data);
            T? value = Resolved.Deserialize(ref reader, Shape, Resolved.StartingContext);
            return reader.End ? Required(value) : Trailing(data.Length - reader.Consumed);
        }

        internal async ValueTask<Fin<T>> ReadAsync(PipeReader reader, CancellationToken token) {
            T? value = await Resolved.DeserializeAsync(reader, Shape, token).ConfigureAwait(false);
            ReadResult rest = await reader.ReadAtLeastAsync(1, token).ConfigureAwait(false);
            long trailing = rest.Buffer.Length;
            reader.AdvanceTo(rest.Buffer.Start);
            return (rest.IsCanceled, rest.IsCompleted, trailing) switch {
                (true, _, _) => Errors.Cancelled,
                (false, true, 0) => Required(value),
                _ => Trailing(trailing),
            };
        }
    }

    public sealed record Cbor(
        Func<CborWriter, T, LanguageExt.Unit> WriteItem,
        Func<CborReader, Fin<T>> ReadItem,
        CborConformanceMode Conformance = CborConformanceMode.Canonical) : StoreCodec<T> {
        internal byte[] Encoded(T value) => Written(value).Encode();

        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> writer) {
            CborWriter cbor = Written(value);
            writer.Advance(cbor.Encode(writer.GetSpan(cbor.BytesWritten)));
            return unit;
        }

        internal Fin<T> Decoded(ReadOnlyMemory<byte> data) {
            CborReader reader = new(data, Conformance);
            return ReadItem(reader).Bind(value => reader is { BytesRemaining: 0, CurrentDepth: 0 }
                ? Required(value)
                : Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: reader.BytesRemaining, Depth: reader.CurrentDepth)));
        }

        internal async ValueTask<Fin<T>> ReadAsync(PipeReader reader, CancellationToken token) {
            MemoryStream owned = new();
            await using ConfiguredAsyncDisposable disposal = owned.ConfigureAwait(false);
            await reader.CopyToAsync(owned, token).ConfigureAwait(false);
            return Decoded(owned.GetBuffer().AsMemory(0, (int)owned.Length));
        }

        private CborWriter Written(T value) {
            CborWriter writer = new(Conformance, convertIndefiniteLengthEncodings: true);
            _ = WriteItem(writer, value);
            return writer;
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
        => Guarded(DataReason.Invalid, () => Present(value).Map(held => new EncodedBytes(Kind, this switch {
            Json { Info: var info } => JsonSerializer.SerializeToUtf8Bytes(held, info),
            MsgPack pack => pack.Encoded(held),
            Cbor cbor => cbor.Encoded(held),
        })));

    public Fin<LanguageExt.Unit> Encode(T value, IBufferWriter<byte> writer)
        => Guarded(DataReason.Invalid, () => Present(value).Map(held => this switch {
            Json json => json.WriteTo(held, writer),
            MsgPack pack => pack.WriteTo(held, writer),
            Cbor cbor => cbor.WriteTo(held, writer),
        }));

    public IO<LanguageExt.Unit> Write(T value, PipeWriter writer)
        => IO.lift(Present(value))
            .Bind(held => this switch {
                Json { Info: var info } => IO.liftAsync(env => JsonSerializer.SerializeAsync(writer, held, info, env.Token).ToUnit()),
                MsgPack pack => IO.liftVAsync(env => pack.WriteAsync(held, writer, env.Token).ToUnit()).Bind(_ => Flushed(writer)),
                Cbor cbor => IO.lift(() => cbor.WriteTo(held, writer)).Bind(_ => Flushed(writer)),
            })
            .MapFail(error => Classified(DataReason.Invalid, error));

    private static IO<LanguageExt.Unit> Flushed(PipeWriter writer)
        => IO.liftVAsync(env => writer.FlushAsync(env.Token)).Bind(static result => result.IsCanceled ? IO.fail<LanguageExt.Unit>(Errors.Cancelled) : IO.pure(unit));

    public Fin<T> Decode(EncodedBytes bytes) => Decoding(bytes.Kind, new ReadOnlySequence<byte>(bytes.Bytes), static data => data.First);

    public Fin<T> Decode(CodecKind kind, in ReadOnlySequence<byte> bytes) => Decoding(kind, bytes, static data => data.ToArray());

    internal IO<T> Read(Stream stream)
        => IO.lift(() => PipeReader.Create(stream, new StreamPipeReaderOptions(leaveOpen: true)))
            .Using(reader => Read(Kind, reader), static reader => IO.liftVAsync(() => reader.CompleteAsync().ToUnit()));

    public IO<T> Read(CodecKind kind, PipeReader reader)
        => IO.lift(Accepted(kind))
            .Bind(_ => IO.liftVAsync(env => this switch {
                Json json => json.ReadAsync(reader, env.Token),
                MsgPack pack => pack.ReadAsync(reader, env.Token),
                Cbor cbor => cbor.ReadAsync(reader, env.Token),
            }))
            .Bind(static decoded => IO.lift(decoded))
            .MapFail(error => Classified(DataReason.Unreadable, error));

    internal Fin<T> Required(T? value) => value is null ? Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T))) : value;

    internal Fault<DataReason> Trailing(long count) => Fault.Of(DataReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: count));

    private Fin<T> Decoding(CodecKind kind, ReadOnlySequence<byte> data, Func<ReadOnlySequence<byte>, ReadOnlyMemory<byte>> owned)
        => Accepted(kind).Bind(_ => Guarded(DataReason.Unreadable, () => this switch {
            Json json => json.Decoded(data),
            MsgPack pack => pack.Decoded(in data),
            Cbor cbor => cbor.Decoded(owned(data)),
        }));

    private Fin<LanguageExt.Unit> Accepted(CodecKind kind) => Fault.Unless(kind == Kind, DataReason.Unreadable, (Codec: Kind, Bytes: kind));

    private Fin<T> Present(T value) => value is null ? Fault.Of(DataReason.Invalid, (Codec: Kind, Value: typeof(T))) : value;

    private Fin<TResult> Guarded<TResult>(DataReason reason, Func<Fin<TResult>> body) => Try.lift(body).Run().MapFail(error => Classified(reason, error));

    private Error Classified(DataReason reason, Error error)
        => DataReason.Any(error, static _ => true)
            || DataReason.IsCancelled(error)
            || (error.HasException<IOException>() && !error.HasException<EndOfStreamException>())
            ? error
            : Fault.Of(reason, (Codec: Kind, Value: typeof(T)), inner: error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    internal static ImmutableArray<IMessagePackConverterFactory> BuiltInFactories { get; } = [CollectionConverterFactory.Instance, MarshaledConverterFactory.Derived];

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

    public static MessagePackSerializer MessagePack(params ReadOnlySpan<IMessagePackConverterFactory> extra)
        => extra.IsEmpty
            ? s_messagePack
            : s_messagePack with { ConverterFactories = [.. extra, .. BuiltInFactories] };

    public static IMessagePackConverterFactory Keyed<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
        where TKey : notnull
        where TError : class, IValidationError<TError>
        => MarshaledConverterFactory.Of(typeof(TValue), [typeof(TValue), typeof(TKey), typeof(TError)]);

#if NET11_0_OR_GREATER
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => options.GetTypeInfo<T>();
#else
    public static StoreCodec<T> Json<T>(JsonSerializerOptions options) => (JsonTypeInfo<T>)options.GetTypeInfo(typeof(T));
#endif

    internal static MethodInfo Family(Delegate family) => family.Method.GetGenericMethodDefinition();

    internal static TDelegate Closed<TDelegate>(MethodInfo family, Type[] arguments) where TDelegate : Delegate => family.MakeGenericMethod(arguments).CreateDelegate<TDelegate>();

    internal static Option<Type[]> KeyedBy(Type type)
        => KeyedBy(type, toSeq(type.GetInterfaces())
            .Filter(face => face.IsGenericType
                && face.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>)
                && face.GenericTypeArguments[0] == type
                && !face.GenericTypeArguments[1].IsByRefLike
                && typeof(IConvertible<>).MakeGenericType(face.GenericTypeArguments[1]).IsAssignableFrom(type))
            .Map(static face => face.GenericTypeArguments)
            .Strict());

    internal static TValue FromKey<TValue, TKey, TError>(TKey key)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => (TValue.Validate(key, provider: null, out TValue? item), item) switch {
            (null, { } held) => held,
            (var refusal, _) => throw new FormatException(string.Create(CultureInfo.InvariantCulture, $"{typeof(TValue).Name} refuses {key}: {refusal}")),
        };

    private static Option<Type[]> KeyedBy(Type type, Seq<Type[]> factories)
        => factories.IsEmpty
            ? None
            : toSeq(type.GetCustomAttributes<ObjectFactoryAttribute>(inherit: false))
                  .Filter(static attribute => !attribute.Type.IsByRefLike && attribute.UseForSerialization is not SerializationFrameworks.None)
                  .Choose(attribute => factories.Find(arguments => arguments[1] == attribute.Type))
                  .Head
              || toSeq(type.GetInterfaces())
                  .Filter(static face => face.IsGenericType && face.GetGenericTypeDefinition() == typeof(IKeyedObject<>) && !face.GenericTypeArguments[0].IsByRefLike)
                  .Choose(face => factories.Find(arguments => arguments[1] == face.GenericTypeArguments[0]))
                  .Head
              || factories.Head;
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

file static class CollectionIo {
    internal static ITypeShape<T> ShapeFor<T>(ITypeShapeProvider provider) => provider.GetTypeShape<T>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<T>();

    internal static TCollection ReadArray<TItem, TCollection>(
        ref MessagePackReader reader,
        SerializationContext context,
        int count,
        MessagePackConverter<TItem?> elementConverter,
        Func<ReadOnlySpan<TItem?>, TCollection> build) {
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

        List<TItem?> items = [];
        for (int i = 0; i < count; i++) {
            context.CancellationToken.ThrowIfCancellationRequested();
            items.Add(elementConverter.Read(ref reader, context));
        }

        return build(CollectionsMarshal.AsSpan(items));
    }

    internal static TMap ReadMap<TKey, TValue, TMap>(
        ref MessagePackReader reader,
        SerializationContext context,
        int count,
        MessagePackConverter<TKey> keyConverter,
        MessagePackConverter<TValue?> valueConverter,
        Func<ReadOnlySpan<(TKey, TValue?)>, TMap> build) {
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

        List<(TKey, TValue?)> items = [];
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
            ? StoreCodec.Closed<Func<ITypeShapeProvider, MessagePackConverter>>(family, type.GenericTypeArguments)(
                context.TypeShapeProvider ?? StoreCodec.Shapes)
            : null;

    private static OptionConverter<T> CreateOption<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T>(provider));

    private static SeqConverter<T> CreateSeq<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T?>(provider));

    private static LstConverter<T> CreateLst<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T?>(provider));

    private static ArrConverter<T> CreateArr<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T?>(provider));

    private static SetConverter<T> CreateSet<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T?>(provider));

    private static HashSetConverter<T> CreateHashSet<T>(ITypeShapeProvider provider) => new(CollectionIo.ShapeFor<T?>(provider));

    private static MapConverter<TKey, TValue> CreateMap<TKey, TValue>(ITypeShapeProvider provider)
        => new(CollectionIo.ShapeFor<TKey>(provider), CollectionIo.ShapeFor<TValue?>(provider));

    private static HashMapConverter<TKey, TValue> CreateHashMap<TKey, TValue>(ITypeShapeProvider provider)
        => new(CollectionIo.ShapeFor<TKey>(provider), CollectionIo.ShapeFor<TValue?>(provider));
}

file sealed class OptionConverter<T>(ITypeShape<T> elementShape) : MessagePackConverter<Option<T>> {
    public override Option<T> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return None;

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count switch {
            0 => None,
            1 => context.GetConverter(elementShape).Read(ref reader, context) is { } item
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
        context.GetConverter(elementShape).Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() {
            ["type"] = "array",
            ["items"] = context.GetJsonSchema(elementShape),
            ["minItems"] = 0,
            ["maxItems"] = 1,
        };
}

file sealed class SeqConverter<T>(ITypeShape<T?> elementShape) : MessagePackConverter<Seq<T?>> {
    public override Seq<T?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count is 0 ? [] : CollectionIo.ReadArray<T, Seq<T?>>(ref reader, context, count, context.GetConverter(elementShape), LanguageExt.Seq.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in Seq<T?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<T?> elementConverter = context.GetConverter(elementShape);
        ReadOnlySpan<T?> items = value.AsSpan();
        writer.WriteArrayHeader(items.Length);
        for (int i = 0; i < items.Length; i++)
            elementConverter.Write(ref writer, in items[i], context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class LstConverter<T>(ITypeShape<T?> elementShape) : MessagePackConverter<Lst<T?>> {
    public override Lst<T?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count is 0 ? [] : CollectionIo.ReadArray<T, Lst<T?>>(ref reader, context, count, context.GetConverter(elementShape), LanguageExt.List.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in Lst<T?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<T?> elementConverter = context.GetConverter(elementShape);
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class ArrConverter<T>(ITypeShape<T?> elementShape) : MessagePackConverter<Arr<T?>> {
    public override Arr<T?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count is 0 ? [] : CollectionIo.ReadArray<T, Arr<T?>>(ref reader, context, count, context.GetConverter(elementShape), LanguageExt.Arr.create);
    }

    public override void Write(ref MessagePackWriter writer, in Arr<T?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<T?> elementConverter = context.GetConverter(elementShape);
        ReadOnlySpan<T?> items = value.AsSpan();
        writer.WriteArrayHeader(items.Length);
        for (int i = 0; i < items.Length; i++)
            elementConverter.Write(ref writer, in items[i], context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class SetConverter<T>(ITypeShape<T?> elementShape) : MessagePackConverter<Set<T?>> {
    public override Set<T?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count is 0 ? [] : CollectionIo.ReadArray<T, Set<T?>>(ref reader, context, count, context.GetConverter(elementShape), LanguageExt.Set.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in Set<T?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<T?> elementConverter = context.GetConverter(elementShape);
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class HashSetConverter<T>(ITypeShape<T?> elementShape) : MessagePackConverter<LanguageExt.HashSet<T?>> {
    public override LanguageExt.HashSet<T?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadArrayHeader();
        return count is 0 ? [] : CollectionIo.ReadArray<T, LanguageExt.HashSet<T?>>(ref reader, context, count, context.GetConverter(elementShape), LanguageExt.HashSet.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in LanguageExt.HashSet<T?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<T?> elementConverter = context.GetConverter(elementShape);
        writer.WriteArrayHeader(value.Count);
        foreach (T? item in value)
            elementConverter.Write(ref writer, in item, context);
    }

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape)
        => new() { ["type"] = "array", ["items"] = context.GetJsonSchema(elementShape) };
}

file sealed class MapConverter<TKey, TValue>(
    ITypeShape<TKey> keyShape,
    ITypeShape<TValue?> valueShape) : MessagePackConverter<Map<TKey, TValue?>> {
    public override Map<TKey, TValue?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadMapHeader();
        return count is 0
            ? []
            : CollectionIo.ReadMap<TKey, TValue, Map<TKey, TValue?>>(ref reader, context, count, context.GetConverter(keyShape), context.GetConverter(valueShape), LanguageExt.Map.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in Map<TKey, TValue?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<TKey> keyConverter = context.GetConverter(keyShape);
        MessagePackConverter<TValue?> valueConverter = context.GetConverter(valueShape);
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
    ITypeShape<TKey> keyShape,
    ITypeShape<TValue?> valueShape) : MessagePackConverter<HashMap<TKey, TValue?>> {
    public override HashMap<TKey, TValue?> Read(ref MessagePackReader reader, SerializationContext context) {
        if (reader.TryReadNil())
            return [];

        context.DepthStep();
        int count = reader.ReadMapHeader();
        return count is 0
            ? []
            : CollectionIo.ReadMap<TKey, TValue, HashMap<TKey, TValue?>>(
                ref reader, context, count, context.GetConverter(keyShape), context.GetConverter(valueShape), LanguageExt.HashMap.createRange);
    }

    public override void Write(ref MessagePackWriter writer, in HashMap<TKey, TValue?> value, SerializationContext context) {
        context.DepthStep();
        MessagePackConverter<TKey> keyConverter = context.GetConverter(keyShape);
        MessagePackConverter<TValue?> valueConverter = context.GetConverter(valueShape);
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

file sealed class MarshaledConverter<T, TSurrogate>(IMarshaler<T, TSurrogate> marshaler, ITypeShape<TSurrogate> shape) : MessagePackConverter<T> {
    public override bool PreferAsyncSerialization => true;

    public override T? Read(ref MessagePackReader reader, SerializationContext context)
        => marshaler.Unmarshal(context.GetConverter(shape).Read(ref reader, context));

    public override void Write(ref MessagePackWriter writer, in T? value, SerializationContext context)
        => context.GetConverter(shape).Write(ref writer, marshaler.Marshal(value), context);

    public override async ValueTask<T?> ReadAsync(MessagePackAsyncReader reader, SerializationContext context)
        => marshaler.Unmarshal(await context.GetConverter(shape).ReadAsync(reader, context).ConfigureAwait(false));

    public override ValueTask WriteAsync(MessagePackAsyncWriter writer, T? value, SerializationContext context)
        => context.GetConverter(shape).WriteAsync(writer, marshaler.Marshal(value), context);

    public override JsonObject? GetJsonSchema(JsonSchemaContext context, ITypeShape typeShape) => context.GetJsonSchema(shape);
}

file sealed class MarshaledConverterFactory(Func<Type, ITypeShape?, Option<Type>> derive) : IMessagePackConverterFactory {
    private static readonly MethodInfo s_family = StoreCodec.Family(Marshaled<InstantMarshaler, Instant, Int128>);

    private static readonly FrozenDictionary<Type, Type> s_extensions = toSeq(typeof(StoreCodec).Assembly.GetCustomAttributes<TypeShapeExtensionAttribute>())
        .Choose(static extension => Optional(extension.Marshaler).Map(marshaler => (extension.Target, Marshaler: marshaler)))
        .ToFrozenDictionary(static extension => extension.Target, static extension => extension.Marshaler);

    internal static MarshaledConverterFactory Derived { get; } = new(static (type, shape) => shape is ISurrogateTypeShape
        ? None
        : Extension(type) || (shape is null ? None : StoreCodec.KeyedBy(type).Map(Keyed)));

    internal static MarshaledConverterFactory Of(Type target, Type[] keyed) => new((type, _) => type == target ? Some(Keyed(keyed)) : None);

    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context)
        => Created(derive(type, shape), context.TypeShapeProvider ?? StoreCodec.Shapes);

    private static MessagePackConverter? Created(Option<Type> marshaler, ITypeShapeProvider provider)
        => marshaler.Bind(Closing).Match<MessagePackConverter?>(
            Some: arguments => StoreCodec.Closed<Func<ITypeShapeProvider, MessagePackConverter>>(s_family, arguments)(provider),
            None: static () => null);

    private static MarshaledConverter<T, TSurrogate> Marshaled<TMarshaler, T, TSurrogate>(ITypeShapeProvider provider)
        where TMarshaler : IMarshaler<T, TSurrogate>, new()
        => new(new TMarshaler(), provider.GetTypeShape<TSurrogate>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<TSurrogate>());

    private static Option<Type[]> Closing(Type marshaler)
        => toSeq(marshaler.GetInterfaces())
            .Find(static face => face.IsConstructedGenericType && face.GetGenericTypeDefinition() == typeof(IMarshaler<,>))
            .Map(Type[] (face) => [marshaler, .. face.GenericTypeArguments]);

    private static Option<Type> Extension(Type type)
        => s_extensions.TryGetValue(type.IsConstructedGenericType ? type.GetGenericTypeDefinition() : type, out Type? marshaler)
            ? Some(marshaler.IsGenericTypeDefinition ? marshaler.MakeGenericType(type.GenericTypeArguments) : marshaler)
            : None;

    private static Type Keyed(Type[] arguments)
        => (arguments is [{ IsValueType: false }, { IsValueType: true }, _] ? typeof(NullableKeyMarshaler<,,>) : typeof(KeyMarshaler<,,>)).MakeGenericType(arguments);
}

file sealed class LanguageExtJson : IJsonTypeInfoResolver {
    private static readonly MethodInfo s_patch = StoreCodec.Family(Patched<object>);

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
        => type switch {
            { IsConstructedGenericType: true, GenericTypeArguments: [{ IsConstructedGenericType: true } inner] }
                when type.GetGenericTypeDefinition() == typeof(Option<>) && inner.GetGenericTypeDefinition() == typeof(Option<>)
                => StoreCodec.Closed<Func<JsonSerializerOptions, JsonTypeInfo>>(s_patch, inner.GenericTypeArguments)(options),
            { IsConstructedGenericType: true } when s_families.TryGetValue(type.GetGenericTypeDefinition(), out MethodInfo? family)
                => StoreCodec.Closed<Func<JsonSerializerOptions, JsonTypeInfo>>(family, type.GenericTypeArguments)(options),
            _ => null,
        };

    private static JsonTypeInfo<Option<Option<TItem>>> Patched<TItem>(JsonSerializerOptions options)
        => JsonMetadataServices.CreateValueInfo<Option<Option<TItem>>>(options, new OptionPatchJson<TItem>());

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
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? None : Optional(JsonSerializer.Deserialize<T>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize(writer, held, options), None: writer.WriteNullValue);
}

file sealed class OptionPatchJson<T> : JsonConverter<Option<Option<T>>> {
    public override Option<Option<T>> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType switch {
            JsonTokenType.Null => None,
            JsonTokenType.StartArray when reader.Read() && reader.TokenType is not JsonTokenType.EndArray
                && JsonSerializer.Deserialize<Option<T>>(ref reader, options) is var item
                && reader.Read() && reader.TokenType is JsonTokenType.EndArray => Some(item),
            _ => throw new JsonException($"Option<Option<{typeof(T).Name}>> expects null or a singleton array"),
        };

    public override void Write(Utf8JsonWriter writer, Option<Option<T>> value, JsonSerializerOptions options)
        => value.Match(
            Some: held => {
                writer.WriteStartArray();
                JsonSerializer.Serialize(writer, held, options);
                writer.WriteEndArray();
            },
            None: writer.WriteNullValue);
}
