using System.Collections.Generic;
using System.ComponentModel;
using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffect<TSelf> where TSelf : class, IEffect<TSelf> {
    public static abstract TSelf Default { get; }

    public static virtual Seq<EffectLook<TSelf>> Looks
        => toSeq(typeof(TSelf).GetProperties(BindingFlags.Public | BindingFlags.Static)).Choose(static property => property.GetValue(null) switch {
            EffectLook<TSelf> look => Some(look),
            TSelf state when state != TSelf.Default => new EffectLook<TSelf>(property.Name, state),
            _ => None,
        });

    public EffectNeeds Needs => EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context);

    public EffectContext After(float mix, EffectContext context) => context;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectLook<T>(string Name, T State) where T : class, IEffect<T> {
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }
}

public closed record EffectResult {
    public sealed record Picture(PixelPass Pass) : EffectResult;

    public sealed record Layer(PixelPass Pass) : EffectResult;

    public sealed record Light(PixelPass Pass) : EffectResult;

    public sealed record Movement(Seq<WarpSample> Samples) : EffectResult {
        public Movement(CoordinateMap map) : this([new WarpSample(map, Vector4.One)]) { }
    }

    public static implicit operator EffectResult(PixelPass pass) => new Picture(pass);

    public static Option<EffectResult> Graded(PixelPass input, Option<ColorTransform> transform)
        => transform.Map(EffectResult (grade) => new Picture(new PixelPass.Point(input, grade)));

    internal Fin<PixelPass> Joined(PixelPass input, Effect effect, EffectContext context)
        => this switch {
            Picture { Pass: var pass } => effect.Where.Masks(input, context).Map(masks => effect.Blend.Mixed(input, pass.Exposed(effect.Exposure), effect.Mixed, masks).IfNone(input)),
            Layer { Pass: var pass } => effect.Where.Masks(input, context).Map(masks => effect.Blend.Layered(input, pass.Exposed(effect.Exposure), effect.Mixed, masks)),
            Light { Pass: var pass } => effect.Where.Masks(input, context).Map(PixelPass (masks) =>
                (effect.Blend == BlendingMode.Normal ? BlendingMode.Add : effect.Blend).Composite(input, pass.Exposed(effect.Exposure).Opaque, effect.Mixed, masks, AlphaComposition.SrcAtop)),
            Movement { Samples: var samples } => effect.Where.Plane(input, context).Map(plane =>
                effect.Blend.Mixed(input, new PixelPass.Warped(input, samples) { Share = new VaryingNumber(effect.Mixed, Coverage: plane) }, 1f, []).IfNone(input)),
        };
}

public sealed record EffectNeeds {
    public static EffectNeeds None { get; } = new();

    public Seq<GuideRole> Guides { get; init; }
    public Seq<Guid> Lights { get; init; }
    public Seq<Guid> Owners { get; init; }
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
    public bool Subject { get; init; }
    public bool Time { get; init; }

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => new() {
            Guides = (left.Guides + right.Guides).Distinct(),
            Lights = (left.Lights + right.Lights).Distinct(),
            Owners = (left.Owners + right.Owners).Distinct(),
            Images = (left.Images + right.Images).Distinct(),
            Luts = (left.Luts + right.Luts).Distinct(),
            Subject = left.Subject || right.Subject,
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
    public Option<float> Exposure { get; init; }
    public Option<Property<Effect>> Main { get; init; }
    public Option<string> Preset { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;

    public abstract Type StateType { get; }

    public abstract Seq<(string Name, Effect Effect)> Looks { get; }

    public string Name => StateShape.Worded(Preset.IfNone(() => StateType.Name));

    public abstract Effect First { get; }

    public abstract Seq<Effect> Around(Effect effect, int count);

    public static EffectKind<T> Of<T>(Guid id, EffectStage stage, EffectFamily family, Option<Property<Effect>> main = default) where T : class, IEffect<T>
        => new(id, stage, family, T.Default) { Main = main };

    // --- [STORED_TEXT]

    internal abstract Fin<Effect> Decoded(Guid id, JsonNode state, JsonSerializerOptions options);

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

    public override Seq<(string Name, Effect Effect)> Looks
        => T.Looks.Map(look => (look.Name, Opened(Id, look.State) with {
        Exposure = (look.Exposure || Exposure).IfNone(0f), Blend = look.Blend, Where = look.Where.Layers.IsEmpty ? Where : look.Where, Motions = look.Motions,
    }));

    public override Effect First => Opened(Id, State) with { Where = Where };

    public override Seq<Effect> Around(Effect effect, int count) => Main.IfNone(static () => Property.Of(static (Effect held) => held.Mix)).Across(effect, count);

    internal override Fin<Effect> Decoded(Guid id, JsonNode state, JsonSerializerOptions options)
        => Try.lift(() => Optional(Laid(JsonSerializer.SerializeToNode(State, options), state).Deserialize<T>(options))).Run()
            .Bind(static read => read.ToFin(Errors.ParseError(nameof(State))))
            .Map(held => Opened(id, held))
            .MapFail(error => Fault.Of(ImagingReason.Malformed, Id, inner: error));

    internal override JsonNode Encoded(Effect effect, JsonSerializerOptions options) => JsonSerializer.SerializeToNode(((Effect<T>)effect).State, options) ?? new JsonObject();

    private Effect Opened(Guid id, T state) => new Effect<T>(id, this, state) { Exposure = Exposure.IfNone(0f) };
}

public abstract record Effect(Guid Id, EffectKind Kind) : IDomains<Effect> {
    public static Seq<DomainRule<Effect>> Domains { get; } = [
        DomainRule.Of(static (Effect effect) => effect.Mix, static _ => Scale.Percent),
        DomainRule.Of(static (Effect effect) => effect.Exposure, static _ => Scale.Free.Within(-10d, 10d)),
    ];

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;
    [Description("Stops of light a drawn layer gains before it joins the picture")] public float Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }

    public Effect Replacing(Effect held) => this with { Id = held.Id, On = held.On, Mix = held.Mix, Where = held.Where.Layers.IsEmpty ? Where : held.Where };

    public bool Plain => Blend == BlendingMode.Normal && Where.Layers.IsEmpty && Motions.IsEmpty;
    public bool Runs => On && Mix is not 0f;
    internal float Mixed => Kind.Mixes ? Mix : 1f;
    internal Fin<Effect> Supported => Fault.Unless((Kind.Mixes || Plain) && (Kind.Exposure.IsSome || Exposure is 0f), ImagingReason.Unsupported, Kind.Id).Map(_ => this);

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
    public override EffectNeeds Needs => Motions.Fold(State.Needs + Where.Needs, static (needs, motion) => needs + motion.Clock.Needs);

    public override TResult Read<TResult>(EffectReader<TResult> reader) => reader.Read(this);

    internal override Fin<Option<EffectStep>> Stepped(PixelPass input, EffectContext context)
        => from state in Motions.FoldM(State, (held, motion) => motion.Moved(held, context)).As()
           from found in state.Pass(input, context)
           from step in found.Traverse(result => result.Joined(input, this, context).Map(mixed => new EffectStep(this, input, result, mixed, Where.Layers.IsEmpty ? state.After(Mixed, context) : context))).As()
           select step;
}
