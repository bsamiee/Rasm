using Rasm.UI.Editing.Properties;
using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record EffectKind(Guid Id, string Name, EffectStage Stage, EffectFamily Family) {
    private const string Discriminator = "$type";

    public bool Mixes { get; init; } = true;
    public bool Initial { get; init; }
    public Option<Property<Effect>> Main { get; init; }

    public abstract Effect First { get; }

    public abstract Seq<Effect> Around(Effect effect, int count);

    public static EffectKind<T> Of<T>(Guid id, EffectStage stage, EffectFamily family, Option<Property<Effect>> main = default) where T : class, IEffect<T>
        => new(id, typeof(T).Name, stage, family, T.Default) { Main = main };

    // --- [STORED_TEXT]

    internal abstract Fin<Effect> Decoded(Guid id, bool on, float mix, JsonNode state, JsonSerializerOptions options);

    internal abstract JsonNode Encoded(Effect effect, JsonSerializerOptions options);

    private protected static JsonNode? Laid(JsonNode? first, JsonNode? stored)
        => (first, stored) switch {
            (JsonObject held, JsonObject over) when JsonNode.DeepEquals(held[Discriminator], over[Discriminator]) => new JsonObject(
                held.Select(member => KeyValuePair.Create(member.Key, over.TryGetPropertyValue(member.Key, out JsonNode? value) ? Laid(member.Value, value) : member.Value?.DeepClone()))
                    .Concat(over.Where(member => !held.ContainsKey(member.Key)).Select(static member => KeyValuePair.Create(member.Key, member.Value?.DeepClone())))),
            _ => stored?.DeepClone(),
        };
}

public sealed record EffectKind<T>(Guid Id, string Name, EffectStage Stage, EffectFamily Family, T State) : EffectKind(Id, Name, Stage, Family) where T : class, IEffect<T> {
    public override Effect First => new Effect<T>(Id, this, State);

    public override Seq<Effect> Around(Effect effect, int count) => Main.IfNone(static () => Property.Of((Effect held) => held.Mix)).Across(effect, count);

    internal override Fin<Effect> Decoded(Guid id, bool on, float mix, JsonNode state, JsonSerializerOptions options)
        => Try.lift(() => Optional(Laid(JsonSerializer.SerializeToNode(State, options), state).Deserialize<T>(options))).Run()
            .Bind(static read => read.ToFin(Errors.ParseError(nameof(State))))
            .Map(Effect (held) => new Effect<T>(id, this, held) { On = on, Mix = mix })
            .MapFail(error => Fault.Of(ImagingReason.Malformed, Id, inner: error));

    internal override JsonNode Encoded(Effect effect, JsonSerializerOptions options) => JsonSerializer.SerializeToNode(((Effect<T>)effect).State, options) ?? new JsonObject();
}
