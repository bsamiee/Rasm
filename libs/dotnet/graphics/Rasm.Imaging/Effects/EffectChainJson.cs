using System.Collections.Generic;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime.Serialization.SystemTextJson;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Values;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record EffectEntry(Guid Id, Guid Kind, JsonNode State) {
    public static EffectEntry Plain { get; } = new(Guid.Empty, Guid.Empty, new JsonObject());

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    public Option<Coverage> Modulation { get; init; }
    public Seq<Motion> Motions { get; init; }

    public static EffectEntry Of(Effect effect, JsonSerializerOptions options)
        => new(effect.Id, effect.Kind.Id, effect.Kind.Encoded(effect, options)) {
            On = effect.On,
            Mix = effect.Mix,
            Exposure = effect.Kind.Exposure.Map(_ => effect.Exposure),
            Blend = effect.Blend,
            Where = effect.Where,
            Modulation = effect.Modulation.Layers.IsEmpty && !effect.Where.Layers.Exists(LegacyModulation)
                ? None : Some(effect.Modulation),
            Motions = effect.Motions,
        };

    public Fin<Effect> Read(EffectCatalog catalog, JsonSerializerOptions options)
        => from kind in catalog.Find(Kind).ToFin(Fault.Of(ImagingReason.Missing, Kind))
           from effect in kind.Decoded(Id, State, options)
           let legacy = Modulation.IsSome ? [] : toSeq(Where.Layers.Rev().TakeWhile(LegacyModulation)).Rev().Strict()
           from supported in (effect with {
               On = On,
               Mix = Mix,
               Exposure = Exposure.IfNone(effect.Exposure),
               Blend = Blend,
               Motions = Motions,
               Where = legacy.IsEmpty ? Where : new Coverage(Where.Layers.Take(Where.Layers.Count - legacy.Count)),
               Modulation = Modulation.IfNone(() => new Coverage(legacy)),
           }).Supported
           select supported;

    private static bool LegacyModulation(CoverageLayer layer)
        => layer.Operation == MaskOperation.Multiply && layer.Response.Knots is
               [{ X: var start, Y: var first }, { X: var middle, Y: var mid }, { X: var end, Y: var last }]
            && start == Fraction.MinValue && middle == Fraction.Half && end == Fraction.MaxValue
            && (first == Fraction.MaxValue || last == Fraction.MaxValue)
            && mid == Fraction.Clamped(float.Lerp((float)first, (float)last, (float)middle));
}

file sealed class ChainConverter(EffectCatalog catalog) : JsonConverter<EffectChain> {
    public override bool HandleNull => true;

    public override EffectChain Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement rows = JsonElement.ParseValue(ref reader);
        Seq<JsonElement> entries = rows.ValueKind is JsonValueKind.Array
            ? toSeq(rows.EnumerateArray())
            : throw new JsonException($"{nameof(EffectChain)} holds no array of entries");
        (ImmutableHashSet<Guid> _, Seq<Effect> effects, Seq<StoredEffect> unread) = entries.Fold(
            (Seen: ImmutableHashSet<Guid>.Empty, Effects: Seq<Effect>(), Unread: Seq<StoredEffect>()),
            (stack, row) => ReadRow(stack, row, options));
        return new EffectChain(effects, unread);
    }

    private (ImmutableHashSet<Guid> Seen, Seq<Effect> Effects, Seq<StoredEffect> Unread) ReadRow(
        (ImmutableHashSet<Guid> Seen, Seq<Effect> Effects, Seq<StoredEffect> Unread) stack, JsonElement row, JsonSerializerOptions options) {
        int at = stack.Effects.Count + stack.Unread.Count;
        Option<Guid> id = row.ValueKind is JsonValueKind.Object && row.TryGetProperty(nameof(EffectEntry.Id), out JsonElement key)
            && key.ValueKind is JsonValueKind.String && key.TryGetGuid(out Guid stored) && stored != Guid.Empty
                ? Some(stored)
                : None;
        bool repeated = id.Exists(stack.Seen.Contains);
        Guid identity = id.Filter(_ => !repeated).IfNone(Guid.CreateVersion7);
        ImmutableHashSet<Guid> seen = stack.Seen.Add(identity);
        Fin<Effect> read = id.Match(
            Some: known => repeated
                ? Fault.Of(ImagingReason.Repeated, known)
                : Try.lift(() => Optional(row.Deserialize<EffectEntry>(options))).Run()
                    .Bind(static found => found.Filter(static entry => entry.State is not null).ToFin(Errors.ParseError(nameof(EffectEntry))))
                    .MapFail(error => Fault.Of(ImagingReason.Malformed, at, inner: error))
                    .Bind(entry => entry.Read(catalog, options)),
            None: () => Fault.Of(ImagingReason.Malformed, at));
        return read.Match(
            Succ: effect => (seen, stack.Effects.Add(effect), stack.Unread),
            Fail: error => (seen, stack.Effects, stack.Unread.Add(Unread(row, identity, at, error))));
    }

    private static StoredEffect Unread(JsonElement row, Guid identity, int at, Error error) {
        bool on = row.ValueKind is not JsonValueKind.Object || !row.TryGetProperty(nameof(Effect.On), out JsonElement enabled) || enabled.ValueKind is not JsonValueKind.False;
        float mix = row.ValueKind is JsonValueKind.Object && row.TryGetProperty(nameof(Effect.Mix), out JsonElement share)
            && share.ValueKind is JsonValueKind.Number && share.TryGetSingle(out float amount) ? amount : 1f;
        return new StoredEffect(identity, at, on, mix, row, error);
    }

    public override void Write(Utf8JsonWriter writer, EffectChain value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.Unread.Fold(
            value.Effects.Select(effect => JsonSerializer.SerializeToElement(EffectEntry.Of(effect, options), options)).ToImmutableList(),
            static (rows, stored) => rows.Insert(int.Clamp(stored.At, 0, rows.Count), stored.Entry)), options);
}

file sealed class VaryingConverterFactory : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(Varying<>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(VaryingConverter<>).MakeGenericType(typeToConvert.GetGenericArguments()));
}

file sealed class VaryingConverter<T> : JsonConverter<Varying<T>> where T : notnull {
    public override Varying<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonNode.Parse(ref reader) switch {
            JsonObject held => new Varying<T>(Member<T>(held, nameof(Varying<>.Value), options)) {
                Follows = Member<Option<Coverage>>(held, nameof(Varying<>.Follows), options), Least = Member<float>(held, nameof(Varying<>.Least), options),
            },
            var number => new Varying<T>(Present(number.Deserialize<T>(options))),
        };

    public override void Write(Utf8JsonWriter writer, Varying<T> value, JsonSerializerOptions options)
        => (value is { Follows.IsNone: true, Least: 0f }
                ? JsonSerializer.SerializeToNode(value.Value, options)
                : new JsonObject {
                    [nameof(value.Value)] = JsonSerializer.SerializeToNode(value.Value, options),
                    [nameof(value.Follows)] = JsonSerializer.SerializeToNode(value.Follows, options),
                    [nameof(value.Least)] = value.Least,
                })
            ?.WriteTo(writer, options);

    private static TMember Member<TMember>(JsonObject held, string name, JsonSerializerOptions options) => Present(held[name].Deserialize<TMember>(options));

    private static TMember Present<TMember>(TMember? read) => read ?? throw new JsonException($"{nameof(Varying<>)} holds no {typeof(TMember).Name}");
}

file sealed class HashMapConverterFactory : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(HashMap<,>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(HashMapConverter<,>).MakeGenericType(typeToConvert.GetGenericArguments()));
}

file sealed class HashMapConverter<TKey, TValue> : JsonConverter<HashMap<TKey, TValue>> where TKey : notnull {
    public override bool HandleNull => false;

    public override HashMap<TKey, TValue> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => HashMap<TKey, TValue>().AddOrUpdateRange(JsonSerializer.Deserialize<Dictionary<TKey, TValue>>(ref reader, options) ?? []);

    public override void Write(Utf8JsonWriter writer, HashMap<TKey, TValue> value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<IReadOnlyDictionary<TKey, TValue>>(writer, value, options);
}

file sealed class UnicolourConverter : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<double[]>(writer, [.. value.ConvertToConfiguration(Configuration.Default).RgbLinear.Triplet.ToArray(), value.Alpha.A], options);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectChainJson {
    internal static JsonTypeInfo<EffectChain> TypeInfo(EffectCatalog catalog)
        => (JsonTypeInfo<EffectChain>)new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = new DefaultJsonTypeInfoResolver {
                Modifiers = {
                    static info => toSeq(info.Properties).Filter(static property => property.Set is null
                        && property.AssociatedParameter is null).Strict().Iter(property => info.Properties.Remove(property)),
                    Cased,
                    static info => (info.Type == typeof(EffectEntry) ? toSeq(info.Properties) : [])
                        .Filter(static property => property.AssociatedParameter is null)
                        .Iter(static property => property.ShouldSerialize = (_, value) => !Equals(value, property.Get?.Invoke(EffectEntry.Plain))),
                },
            },
            IncludeFields = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            AllowOutOfOrderMetadataProperties = true,
            UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip,
            Converters = {
                new ChainConverter(catalog), new VaryingConverterFactory(), new JsonStringEnumConverter(),
                    new ThinktectureJsonConverterFactory(), new OptionConverterFactory(), new SeqConverterFactory(),
                new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()), new HashMapConverterFactory(), new UnicolourConverter(),
            },
        }.ConfigureForNodaTime(NodaTime.DateTimeZoneProviders.Tzdb).GetTypeInfo(typeof(EffectChain));

    private static void Cased(JsonTypeInfo info) {
        Seq<Type> cases = info is { Kind: JsonTypeInfoKind.Object, Type.IsAbstract: true, PolymorphismOptions: null }
            ? toSeq(info.Type.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                .Map(nested => info.Type.IsGenericType ? nested.MakeGenericType(info.Type.GenericTypeArguments) : nested)
                .Filter(nested => nested is { IsClass: true, IsSealed: true } && nested.IsAssignableTo(info.Type)).Strict()
            : [];
        cases.Iter(nested => (info.PolymorphismOptions ??= new JsonPolymorphismOptions()).DerivedTypes.Add(new JsonDerivedType(nested, nested.Name)));
    }
}
