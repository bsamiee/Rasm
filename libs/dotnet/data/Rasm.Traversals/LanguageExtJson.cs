using System.Collections.Generic;
using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Rasm.Traversals;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("JSON of Option, Seq, Lst, Arr, Set, HashSet, Map and HashMap: a missing Option is null, a map is an object by key and every other is an array. A converter in the options for one of these comes first")]
public sealed class LanguageExtJson : IJsonTypeInfoResolver {
    private static readonly Func<JsonSerializerOptions, JsonTypeInfo> s_patch = Patched<object>;

    private static readonly FrozenDictionary<Type, Func<JsonSerializerOptions, JsonTypeInfo>> s_families = new Dictionary<Type, Func<JsonSerializerOptions, JsonTypeInfo>> {
        [typeof(Option<>)] = Optional<object>,
        [typeof(Seq<>)] = Sequence<object>,
        [typeof(Lst<>)] = Listed<object>,
        [typeof(Arr<>)] = Arrayed<object>,
        [typeof(Set<>)] = Ordered<object>,
        [typeof(LanguageExt.HashSet<>)] = Hashed<object>,
        [typeof(Map<,>)] = Mapped<object, object>,
        [typeof(HashMap<,>)] = HashMapped<object, object>,
    }.ToFrozenDictionary();

    public static LanguageExtJson Instance { get; } = new();

    public JsonTypeInfo? GetTypeInfo(Type type, JsonSerializerOptions options)
        => type switch {
            { IsConstructedGenericType: false } => null,
            _ when !s_families.ContainsKey(type.GetGenericTypeDefinition()) || options.Converters.Any(converter => converter.CanConvert(type)) => null,
            { GenericTypeArguments: [{ IsConstructedGenericType: true } inner] }
                when type.GetGenericTypeDefinition() == typeof(Option<>) && inner.GetGenericTypeDefinition() == typeof(Option<>) => Closed(s_patch, inner.GenericTypeArguments)(options),
            _ => Closed(s_families[type.GetGenericTypeDefinition()], type.GenericTypeArguments)(options),
        };

    private static Func<JsonSerializerOptions, JsonTypeInfo> Closed(Func<JsonSerializerOptions, JsonTypeInfo> family, Type[] arguments)
        => family.Method.GetGenericMethodDefinition().MakeGenericMethod(arguments).CreateDelegate<Func<JsonSerializerOptions, JsonTypeInfo>>();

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
