using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
file sealed record EffectEntry([property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] Guid Id, string Kind, JsonNode State) {
    public static EffectEntry Plain { get; } = new(Guid.Empty, "", new JsonObject());

    public bool On { get; init; } = true;
    public Varying<float> Mix { get; init; } = 1f;
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public bool Logarithmic { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }

    public static EffectEntry Of(Effect effect, JsonSerializerOptions options)
        => new(effect.Id, effect.Kind.Key, effect.Kind.Encoded(effect, options)) {
            On = effect.On,
            Mix = effect.Mix,
            Exposure = effect.Kind.Exposure.Map(_ => effect.Exposure),
            Blend = effect.Blend,
            Logarithmic = effect.Logarithmic,
            Where = effect.Where,
            Motions = effect.Motions,
        };

    public Fin<Effect> Read(EffectCatalog catalog, JsonSerializerOptions options)
        => from kind in catalog.Find(Kind).ToFin(Fault.Of(ImagingReason.Missing, Kind))
           from effect in kind.Decoded(Id, State, options)
           from supported in (effect with {
               On = On,
               Mix = Mix,
               Exposure = Exposure.IfNone(effect.Exposure),
               Blend = Blend,
               Logarithmic = Logarithmic,
               Motions = Motions,
               Where = Where,
           }).Supported
           select supported;
}

internal sealed class StandardChainJson : JsonConverter<EffectChain> {
    public override EffectChain? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => JsonSerializer.Deserialize(ref reader, EffectCatalog.Standard.Info);

    public override void Write(Utf8JsonWriter writer, EffectChain value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, value, EffectCatalog.Standard.Info);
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

    public override void Write(Utf8JsonWriter writer, EffectChain value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.Unread.Fold(
            value.Effects.Select(effect => JsonSerializer.SerializeToElement(EffectEntry.Of(effect, options), options)).ToImmutableList(),
            static (rows, stored) => rows.Insert(int.Clamp(stored.At, 0, rows.Count), stored.Entry)), options);

    private (ImmutableHashSet<Guid> Seen, Seq<Effect> Effects, Seq<StoredEffect> Unread) ReadRow(
        (ImmutableHashSet<Guid> Seen, Seq<Effect> Effects, Seq<StoredEffect> Unread) stack, JsonElement row, JsonSerializerOptions options) {
        int at = stack.Effects.Count + stack.Unread.Count;
        Option<Guid> id = Member(row, nameof(EffectEntry.Id)).Bind(static key
            => key.ValueKind is JsonValueKind.String && key.TryGetGuid(out Guid stored) && stored != Guid.Empty ? Some(stored) : None);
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
            Fail: error => (seen, stack.Effects, stack.Unread.Add(new StoredEffect(identity, at, Runs(row), row, error))));
    }

    private static bool Runs(JsonElement row)
        => Member(row, nameof(Effect.On)).ForAll(static on => on.ValueKind is not JsonValueKind.False)
            && Member(row, nameof(Effect.Mix)).Map(static mix => Member(mix, nameof(Varying<>.Value)).IfNone(mix))
                .ForAll(static share => share.ValueKind is not JsonValueKind.Number || !share.TryGetSingle(out float amount) || amount is not 0f);

    private static Option<JsonElement> Member(JsonElement held, string name)
        => held.ValueKind is JsonValueKind.Object && held.TryGetProperty(name, out JsonElement member) ? Some(member) : None;
}

file sealed class VaryingConverter : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsConstructedGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(Varying<>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(VaryingConverter<>).MakeGenericType(typeToConvert.GenericTypeArguments));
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

internal sealed class RowConverter : JsonConverterFactory {
    private sealed class Rows<TRows, TRow> : JsonConverter<TRows> where TRows : unmanaged where TRow : unmanaged {
        public override TRows Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
            TRows held = default;
            JsonSerializer.Deserialize<TRow[]>(ref reader, options).AsSpan().CopyTo(MemoryMarshal.Cast<TRows, TRow>(new Span<TRows>(ref held)));
            return held;
        }

        public override void Write(Utf8JsonWriter writer, TRows value, JsonSerializerOptions options)
            => JsonSerializer.Serialize(writer, MemoryMarshal.Cast<TRows, TRow>(new ReadOnlySpan<TRows>(in value)).ToArray(), options);
    }

    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsDefined(typeof(InlineArrayAttribute), inherit: false);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(Rows<,>).MakeGenericType(typeToConvert, typeToConvert.GetFields()[0].FieldType));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class EffectChainJson(EffectCatalog catalog) {
    private readonly ConditionalWeakTable<Effect, StrongBox<UInt128>> _digests = [];
    private readonly ConditionalWeakTable<Effect, StrongBox<UInt128>> _names = [];
    private readonly ConditionalWeakTable<EffectChain, StrongBox<JsonElement>> _entries = [];
    private readonly Lazy<JsonTypeInfo<EffectChain>> _info = new(() =>
        (JsonTypeInfo<EffectChain>)new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = new DefaultJsonTypeInfoResolver {
                Modifiers = {
                    static info => toSeq(info.Properties).Filter(static property => property.Set is null
                        && property.AssociatedParameter is null).Strict().Iter(property => info.Properties.Remove(property)),
                    static info => (info.Type == typeof(EffectEntry) ? toSeq(info.Properties) : [])
                        .Filter(static property => property.AssociatedParameter is null)
                        .Iter(static property => property.ShouldSerialize = (_, value) => !Equals(value, property.Get?.Invoke(EffectEntry.Plain))),
                },
            },
            AllowOutOfOrderMetadataProperties = true,
            Converters = { new ChainConverter(catalog), new VaryingConverter(), new RowConverter() },
        }.WithCases().GetTypeInfo(typeof(EffectChain)));

    internal JsonTypeInfo<EffectChain> Info => _info.Value;
    internal JsonElement Encoded(EffectChain chain) => _entries.GetOrAdd(chain, held => new(JsonSerializer.SerializeToElement(held, Info))).Value;
    internal UInt128 Digest(Effect effect) => _digests.GetOrAdd(effect, Hashed).Value;

    internal UInt128 Named(Effect effect)
        => _names.GetOrAdd(effect, held => Hashed(held with {
            Mix = 1f,
            Exposure = 0f,
            Blend = BlendingMode.Normal,
            Logarithmic = false,
            Where = Coverage.Whole,
        })).Value;

    private StrongBox<UInt128> Hashed(Effect effect) {
        JsonSerializerOptions options = Info.Options;
        EffectEntry entry = EffectEntry.Of(effect, options) with { Id = Guid.Empty };
        return new(XxHash128.HashToUInt128(JsonSerializer.SerializeToUtf8Bytes(entry, options)));
    }
}
