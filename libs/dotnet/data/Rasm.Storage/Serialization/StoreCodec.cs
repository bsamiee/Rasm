using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.Formats.Cbor;
using System.Globalization;
using System.IO.Hashing;
using System.IO.Pipelines;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Nerdbank.MessagePack;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using PolyType.Utilities;
using Rasm.Traversals;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;

[assembly: TypeShapeExtension(typeof(Instant), Marshaler = typeof(Rasm.Storage.Serialization.InstantMarshaler))]
[assembly: TypeShapeExtension(typeof(NodaTime.Duration), Marshaler = typeof(Rasm.Storage.Serialization.DurationMarshaler))]
[assembly: TypeShapeExtension(typeof(LocalDate), Marshaler = typeof(Rasm.Storage.Serialization.LocalDateMarshaler))]
[assembly: TypeShapeExtension(typeof(Index), Marshaler = typeof(Rasm.Storage.Serialization.IndexMarshaler))]
[assembly: TypeShapeExtension(typeof(Option<>), Marshaler = typeof(Rasm.Storage.Serialization.OptionMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Seq<>), Marshaler = typeof(Rasm.Storage.Serialization.SeqMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Lst<>), Marshaler = typeof(Rasm.Storage.Serialization.LstMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Arr<>), Marshaler = typeof(Rasm.Storage.Serialization.ArrMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Set<>), Marshaler = typeof(Rasm.Storage.Serialization.SetMarshaler<>))]
[assembly: TypeShapeExtension(typeof(HashSet<>), Marshaler = typeof(Rasm.Storage.Serialization.HashSetMarshaler<>))]
[assembly: TypeShapeExtension(typeof(Map<,>), Marshaler = typeof(Rasm.Storage.Serialization.MapMarshaler<,>))]
[assembly: TypeShapeExtension(typeof(HashMap<,>), Marshaler = typeof(Rasm.Storage.Serialization.HashMapMarshaler<,>))]

namespace Rasm.Storage.Serialization;

// --- [TYPES] ---------------------------------------------------------------------------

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
        internal LanguageExt.Unit WriteTo(T value, IBufferWriter<byte> output) {
            JsonSerializerOptions options = Info.Options;
            using Utf8JsonWriter writer = new(output, new JsonWriterOptions {
                Encoder = options.Encoder,
                IndentCharacter = options.IndentCharacter,
                Indented = options.WriteIndented,
                IndentSize = options.IndentSize,
                MaxDepth = options.MaxDepth,
                NewLine = options.NewLine,
            });
            JsonSerializer.Serialize(writer, value, Info);
            return unit;
        }

        internal Fin<T> Decoded(ReadOnlySequence<byte> data) => Required(data.IsSingleSegment ? JsonSerializer.Deserialize(data.FirstSpan, Info) : Segmented(data));

        internal async ValueTask<Fin<T>> ReadAsync(PipeReader reader, CancellationToken token)
            => Required(await JsonSerializer.DeserializeAsync(reader, Info, token).ConfigureAwait(false));

        private T? Segmented(ReadOnlySequence<byte> data) {
            JsonSerializerOptions options = Info.Options;
            Utf8JsonReader reader = new(data, new JsonReaderOptions {
                AllowTrailingCommas = options.AllowTrailingCommas,
                CommentHandling = options.ReadCommentHandling,
                MaxDepth = options.MaxDepth,
            });
            T? value = JsonSerializer.Deserialize(ref reader, Info);
            return reader.Read() ? throw new JsonException(nameof(reader.BytesConsumed)) : value;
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
                : Fault.Of(StorageReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: reader.BytesRemaining, Depth: reader.CurrentDepth)));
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
        => Guarded(StorageReason.Invalid, () => Present(value).Map(held => new EncodedBytes(Kind, this switch {
            Json { Info: var info } => JsonSerializer.SerializeToUtf8Bytes(held, info),
            MsgPack pack => pack.Encoded(held),
            Cbor cbor => cbor.Encoded(held),
        })));

    public Fin<LanguageExt.Unit> Encode(T value, IBufferWriter<byte> writer)
        => Guarded(StorageReason.Invalid, () => Present(value).Map(held => this switch {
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
            .MapFail(error => Classified(StorageReason.Invalid, error));

    private static IO<LanguageExt.Unit> Flushed(PipeWriter writer)
        => IO.liftVAsync(env => writer.FlushAsync(env.Token)).Bind(static result => result.IsCanceled ? IO.fail<LanguageExt.Unit>(Errors.Cancelled) : IO.pure(unit));

    public Fin<T> Decode(EncodedBytes bytes) => Decoding(bytes.Kind, new ReadOnlySequence<byte>(bytes.Bytes));

    public Fin<T> Decode(CodecKind kind, in ReadOnlySequence<byte> bytes) => Decoding(kind, bytes);

    public IO<T> Read(Stream stream)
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
            .MapFail(error => Classified(StorageReason.Unreadable, error));

    internal Fin<T> Required(T? value) => value is null ? Fault.Of(StorageReason.Unreadable, (Codec: Kind, Value: typeof(T))) : value;

    internal Fault<StorageReason> Trailing(long count) => Fault.Of(StorageReason.Unreadable, (Codec: Kind, Value: typeof(T), Trailing: count));

    private Fin<T> Decoding(CodecKind kind, ReadOnlySequence<byte> data)
        => Accepted(kind).Bind(_ => Guarded(StorageReason.Unreadable, () => this switch {
            Json json => json.Decoded(data),
            MsgPack pack => pack.Decoded(in data),
            Cbor cbor => cbor.Decoded(data.IsSingleSegment ? data.First : data.ToArray()),
        }));

    private Fin<LanguageExt.Unit> Accepted(CodecKind kind) => Fault.Unless(kind == Kind, StorageReason.Unreadable, (Codec: Kind, Bytes: kind));

    private Fin<T> Present(T value) => value is null ? Fault.Of(StorageReason.Invalid, (Codec: Kind, Value: typeof(T))) : value;

    private Fin<TResult> Guarded<TResult>(StorageReason reason, Func<Fin<TResult>> body) => Try.lift(body).Run().MapFail(error => Classified(reason, error));

    private Error Classified(StorageReason reason, Error error)
        => StorageReason.Any(error, static _ => true)
            || StorageReason.IsCancelled(error)
            || (error.HasException<IOException>() && !error.HasException<EndOfStreamException>())
            ? error
            : Fault.Of(reason, (Codec: Kind, Value: typeof(T)), inner: error);
}

file sealed class ComplexJson : JsonConverter<Complex> {
    public override Complex Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [double real, double imaginary]
            ? new(real, imaginary) : throw new JsonException($"{nameof(Complex)} expects its real and its imaginary part");

    public override void Write(Utf8JsonWriter writer, Complex value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<double[]>(writer, [value.Real, value.Imaginary], options);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreCodec {
    internal static ImmutableArray<IMessagePackConverterFactory> BuiltInFactories { get; } = [OptionConverterFactory.Instance, MarshaledConverterFactory.Derived];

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
            Converters = { new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()), new ComplexJson() },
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
