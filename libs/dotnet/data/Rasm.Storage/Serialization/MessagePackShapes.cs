using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Text.Json.Nodes;
using Nerdbank.MessagePack;
using NodaTime;
using NodaTime.Text;
using PolyType.Abstractions;
using Rasm.Storage.Watching;

namespace Rasm.Storage.Serialization;

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed class ValueMarshaler : IMarshaler<Instant, Int128>, IMarshaler<NodaTime.Duration, Int128>, IMarshaler<LocalDate, string>, IMarshaler<Index, (int Value, bool IsFromEnd)> {
    public Int128 Marshal(Instant value) => (value - NodaConstants.UnixEpoch).ToInt128Nanoseconds();

    public Int128 Marshal(NodaTime.Duration value) => value.ToInt128Nanoseconds();

    public string Marshal(LocalDate value) => LocalDatePattern.FullRoundtrip.Format(value);

    public (int Value, bool IsFromEnd) Marshal(Index value) => (value.Value, value.IsFromEnd);

    Instant IMarshaler<Instant, Int128>.Unmarshal(Int128 value) => NodaConstants.UnixEpoch + NodaTime.Duration.FromNanoseconds(value);

    NodaTime.Duration IMarshaler<NodaTime.Duration, Int128>.Unmarshal(Int128 value) => NodaTime.Duration.FromNanoseconds(value);

    public LocalDate Unmarshal(string? value)
        => value switch {
            { } text => LocalDatePattern.FullRoundtrip.Parse(text).Value,
            null => throw new FormatException($"{nameof(LocalDate)} received nil"),
        };

    public Index Unmarshal((int Value, bool IsFromEnd) value) => new(value.Value, value.IsFromEnd);
}

public sealed class CollectionMarshaler<T> : IMarshaler<Option<T>, T[]>, IMarshaler<Seq<T>, IEnumerable<T>>, IMarshaler<Lst<T>, IEnumerable<T>>,
    IMarshaler<Arr<T>, IEnumerable<T>>, IMarshaler<Set<T>, IEnumerable<T>>, IMarshaler<LanguageExt.HashSet<T>, IEnumerable<T>> {
    public T[] Marshal(Option<T> value) => value.Match<T[]>(Some: static item => [item], None: static () => []);

    public IEnumerable<T> Marshal(Seq<T> value) => value;

    public IEnumerable<T> Marshal(Lst<T> value) => value;

    public IEnumerable<T> Marshal(Arr<T> value) => value;

    public IEnumerable<T> Marshal(Set<T> value) => value;

    public IEnumerable<T> Marshal(LanguageExt.HashSet<T> value) => value;

    public Option<T> Unmarshal(T[]? value)
        => value switch {
            null or [] => None,
            [{ } item] => Some(item),
            [null] => throw new FormatException($"Option<{typeof(T).Name}> received null element"),
            _ => throw new FormatException(string.Create(CultureInfo.InvariantCulture, $"Option<{typeof(T).Name}> expects 0 or 1 element, got {value.Length}")),
        };

    Seq<T> IMarshaler<Seq<T>, IEnumerable<T>>.Unmarshal(IEnumerable<T>? value) => value is null ? [] : toSeq(value);

    Lst<T> IMarshaler<Lst<T>, IEnumerable<T>>.Unmarshal(IEnumerable<T>? value) => value is null ? [] : toList(value);

    Arr<T> IMarshaler<Arr<T>, IEnumerable<T>>.Unmarshal(IEnumerable<T>? value) => value is null ? [] : toArray(value);

    Set<T> IMarshaler<Set<T>, IEnumerable<T>>.Unmarshal(IEnumerable<T>? value) => value is null ? [] : toSet(value);

    LanguageExt.HashSet<T> IMarshaler<LanguageExt.HashSet<T>, IEnumerable<T>>.Unmarshal(IEnumerable<T>? value) => value is null ? [] : toHashSet(value);
}

public sealed class DictionaryMarshaler<TKey, TValue> : IMarshaler<Map<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>, IMarshaler<HashMap<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>
    where TKey : notnull {
    public IReadOnlyDictionary<TKey, TValue> Marshal(Map<TKey, TValue> value) => value;

    public IReadOnlyDictionary<TKey, TValue> Marshal(HashMap<TKey, TValue> value) => value;

    Map<TKey, TValue> IMarshaler<Map<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>.Unmarshal(IReadOnlyDictionary<TKey, TValue>? value)
        => value is null ? [] : LanguageExt.Map.createRange(value);

    HashMap<TKey, TValue> IMarshaler<HashMap<TKey, TValue>, IReadOnlyDictionary<TKey, TValue>>.Unmarshal(IReadOnlyDictionary<TKey, TValue>? value)
        => value is null ? [] : LanguageExt.HashMap.createRange(value);
}

[GenerateShapeFor<EncodedBytes>]
[GenerateShapeFor<Precondition>]
[GenerateShapeFor<Scope>]
[GenerateShapeFor<Page>]
[GenerateShapeFor<ChangeNotice>]
internal sealed partial class StoreShapes;

internal sealed class OptionConverterFactory : IMessagePackConverterFactory {
    private static readonly MethodInfo s_family = StoreCodec.Family(Create<object>);

    internal static OptionConverterFactory Instance { get; } = new();

    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context)
        => type.IsConstructedGenericType && type.GetGenericTypeDefinition() == typeof(Option<>)
            ? StoreCodec.Closed<Func<ITypeShapeProvider, MessagePackConverter>>(s_family, type.GenericTypeArguments)(context.TypeShapeProvider ?? StoreCodec.Shapes)
            : null;

    private static MessagePackConverter Create<T>(ITypeShapeProvider provider) => new OptionConverter<T>(provider.GetTypeShape<T>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<T>());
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

internal sealed class MarshaledConverterFactory(Func<Type, ITypeShape?, Option<Type>> derive) : IMessagePackConverterFactory {
    private static readonly MethodInfo s_family = StoreCodec.Family(Marshaled<ValueMarshaler, Instant, Int128>);

    private static readonly FrozenDictionary<Type, Type> s_extensions = toSeq(typeof(StoreCodec).Assembly.GetCustomAttributes<TypeShapeExtensionAttribute>())
        .Choose(static extension => Optional(extension.Marshaler).Map(marshaler => (extension.Target, Marshaler: marshaler)))
        .ToFrozenDictionary(static extension => extension.Target, static extension => extension.Marshaler);

    internal static MarshaledConverterFactory Derived { get; } = new(static (type, shape) => shape is ISurrogateTypeShape
        ? None
        : Extension(type) || (shape is null ? None : StoreCodec.KeyedBy(type).Map(Keyed)));

    internal static MarshaledConverterFactory Of(Type target, Type[] keyed) => new((type, _) => type == target ? Some(Keyed(keyed)) : None);

    public MessagePackConverter? CreateConverter(Type type, ITypeShape? shape, in ConverterContext context) {
        ITypeShapeProvider provider = context.TypeShapeProvider ?? StoreCodec.Shapes;
        return derive(type, shape)
            .Bind(marshaler => toSeq(marshaler.GetInterfaces())
                .Find(face => face.IsConstructedGenericType && face.GetGenericTypeDefinition() == typeof(IMarshaler<,>) && face.GenericTypeArguments[0] == type)
                .Map(Type[] (face) => [marshaler, .. face.GenericTypeArguments]))
            .Match<MessagePackConverter?>(
                Some: arguments => StoreCodec.Closed<Func<ITypeShapeProvider, MessagePackConverter>>(s_family, arguments)(provider),
                None: static () => null);
    }

    private static MessagePackConverter Marshaled<TMarshaler, T, TSurrogate>(ITypeShapeProvider provider)
        where TMarshaler : IMarshaler<T, TSurrogate>, new()
        => new MarshaledConverter<T, TSurrogate>(new TMarshaler(), provider.GetTypeShape<TSurrogate>() ?? StoreCodec.Shapes.GetTypeShapeOrThrow<TSurrogate>());

    private static Option<Type> Extension(Type type)
        => s_extensions.TryGetValue(type.IsConstructedGenericType ? type.GetGenericTypeDefinition() : type, out Type? marshaler)
            ? Some(marshaler.IsGenericTypeDefinition ? marshaler.MakeGenericType(type.GenericTypeArguments) : marshaler)
            : None;

    private static Type Keyed(Type[] arguments)
        => (arguments is [{ IsValueType: false }, { IsValueType: true }, _] ? typeof(NullableKeyMarshaler<,,>) : typeof(KeyMarshaler<,,>)).MakeGenericType(arguments);
}
