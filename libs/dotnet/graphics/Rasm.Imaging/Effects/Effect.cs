using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffect<TSelf> where TSelf : class, IEffect<TSelf> {
    public static abstract TSelf Default { get; }

    public static virtual Seq<(string Name, TSelf State)> Looks
        => toSeq(typeof(TSelf).GetProperties(BindingFlags.Public | BindingFlags.Static))
            .Filter(static property => property.PropertyType == typeof(TSelf) && !string.Equals(property.Name, nameof(Default), StringComparison.Ordinal))
            .Choose(static property => Optional(property.GetValue(null)).Map(state => (property.Name, (TSelf)state)));

    public EffectNeeds Needs => EffectNeeds.None;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context);

    public EffectContext After(float mix, EffectContext context) => context;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectNeeds {
    public static EffectNeeds None { get; } = new();

    public Seq<GuideRole> Guides { get; init; }
    public Seq<Guid> Lights { get; init; }
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
    public bool Time { get; init; }

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => new() {
            Guides = (left.Guides + right.Guides).Distinct(),
            Lights = (left.Lights + right.Lights).Distinct(),
            Images = (left.Images + right.Images).Distinct(),
            Luts = (left.Luts + right.Luts).Distinct(),
            Time = left.Time || right.Time,
        };
}

[SmartEnum<int>]
public sealed partial class EffectStage {
    public static readonly EffectStage SceneLight = new(0);
    public static readonly EffectStage Formation = new(1);
    public static readonly EffectStage Display = new(2);
}

[SmartEnum<string>]
public sealed partial class EffectFamily {
    public static readonly EffectFamily Grading = new(nameof(Grading));
    public static readonly EffectFamily Formation = new(nameof(Formation));
    public static readonly EffectFamily Optics = new(nameof(Optics));
    public static readonly EffectFamily Atmosphere = new(nameof(Atmosphere));
    public static readonly EffectFamily Warping = new(nameof(Warping));
    public static readonly EffectFamily Detail = new(nameof(Detail));
    public static readonly EffectFamily Film = new(nameof(Film));
    public static readonly EffectFamily Print = new(nameof(Print));
    public static readonly EffectFamily Video = new(nameof(Video));
    public static readonly EffectFamily Patterns = new(nameof(Patterns));

    private EffectFamily(string caption) : this(JsonNamingPolicy.KebabCaseLower.ConvertName(caption), caption) { }

    public string Caption { get; }
}

public abstract record EffectKind(Guid Id, EffectStage Stage, EffectFamily Family) {
    private const string Discriminator = "$type";

    public bool Mixes { get; init; } = true;
    public bool Initial { get; init; }
    public Option<Property<Effect>> Main { get; init; }
    public Option<string> Preset { get; init; }

    public abstract Type StateType { get; }

    public abstract Seq<(string Name, Effect Effect)> Looks { get; }

    public string Name => StateShape.Worded(Preset.IfNone(() => StateType.Name));

    public abstract Effect First { get; }

    public abstract Seq<Effect> Around(Effect effect, int count);

    public static EffectKind<T> Of<T>(Guid id, EffectStage stage, EffectFamily family, Option<Property<Effect>> main = default) where T : class, IEffect<T>
        => new(id, stage, family, T.Default) { Main = main };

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

public sealed record EffectKind<T>(Guid Id, EffectStage Stage, EffectFamily Family, T State) : EffectKind(Id, Stage, Family) where T : class, IEffect<T> {
    public override Type StateType => typeof(T);

    public override Seq<(string Name, Effect Effect)> Looks => T.Looks.Map(look => (look.Name, (Effect)new Effect<T>(Id, this, look.State)));

    public override Effect First => new Effect<T>(Id, this, State);

    public override Seq<Effect> Around(Effect effect, int count) => Main.IfNone(static () => Property.Of(static (Effect held) => held.Mix)).Across(effect, count);

    internal override Fin<Effect> Decoded(Guid id, bool on, float mix, JsonNode state, JsonSerializerOptions options)
        => Try.lift(() => Optional(Laid(JsonSerializer.SerializeToNode(State, options), state).Deserialize<T>(options))).Run()
            .Bind(static read => read.ToFin(Errors.ParseError(nameof(State))))
            .Map(Effect (held) => new Effect<T>(id, this, held) { On = on, Mix = mix })
            .MapFail(error => Fault.Of(ImagingReason.Malformed, Id, inner: error));

    internal override JsonNode Encoded(Effect effect, JsonSerializerOptions options) => JsonSerializer.SerializeToNode(((Effect<T>)effect).State, options) ?? new JsonObject();
}

public abstract record Effect(Guid Id, EffectKind Kind) : IDomains<Effect> {
    public static Seq<DomainRule<Effect>> Domains { get; } = [DomainRule.Of(static (Effect effect) => effect.Mix, static _ => Scale.Percent)];

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;

    public bool Runs => On && Mix is not 0f;
    internal float Mixed => Kind.Mixes ? Mix : 1f;

    public abstract EffectNeeds Needs { get; }

    public abstract TResult Read<TResult>(EffectReader<TResult> reader);

    internal abstract Fin<Option<EffectStep>> Stepped(PixelPass input, EffectContext context);

    public static Property<Effect, TValue> Setting<T, TValue>(Expression<Func<T, TValue>> member) where T : class, IEffect<T> where TValue : notnull
        => Property.Of(member).Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => effect is Effect<T> held ? held with { State = state } : Fault.Of(ImagingReason.Mismatch, effect.Kind.Id));
}

public abstract record EffectReader<TResult> {
    public abstract TResult Read<T>(Effect<T> effect) where T : class, IEffect<T>;
}

public sealed record Effect<T>(Guid Id, EffectKind<T> Of, T State) : Effect(Id, Of) where T : class, IEffect<T> {
    public override EffectNeeds Needs => State.Needs;

    public override TResult Read<TResult>(EffectReader<TResult> reader) => reader.Read(this);

    internal override Fin<Option<EffectStep>> Stepped(PixelPass input, EffectContext context)
        => State.Pass(input, context).Map(found => found.Bind(pass =>
            BlendingMode.Normal.Mixed(input, pass, Mixed, []).Map(mixed => new EffectStep(this, input, pass, mixed, State.After(Mixed, context)))));
}
