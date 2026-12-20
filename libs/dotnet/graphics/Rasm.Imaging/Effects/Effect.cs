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
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;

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

public sealed record EffectLook<T>(string Key, T State) where T : class, IEffect<T> {
    public Option<string> Caption { get; init; }
    public string Name => Caption.IfNone(Key);
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    public Coverage Modulation { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }
}

public closed record EffectResult {
    public sealed record Picture(PixelPass Pass) : EffectResult;

    public sealed record Layer(PixelPass Pass) : EffectResult {
        public Option<PixelPass> Backdrop { get; init; }
    }

    public sealed record Light(PixelPass Pass) : EffectResult;

    public sealed record Movement(Seq<WarpSample> Samples) : EffectResult {
        public Movement(CoordinateMap map) : this([new WarpSample(map, Vector4.One)]) { }
        public Option<Func<PixelPass, Fin<PixelPass>>> Finish { get; init; }
    }

    public static implicit operator EffectResult(PixelPass pass) => new Picture(pass);

    public static Option<EffectResult> Graded(PixelPass input, Option<ColorTransform> transform) => transform.Map(EffectResult (grade) => new Picture(new PixelPass.Point(input, grade)));

    internal Fin<PixelPass> Joined(PixelPass input, Effect effect, EffectContext context)
        => effect.Where.Masks(input, context, effect.Modulation).Bind(masks => this switch {
            Picture { Pass: PixelPass.Point { Transform: ColorTransform.Affine affine } point }
                when effect.Blend == BlendingMode.Normal && masks.IsEmpty && ReferenceEquals(point.Input, input) && effect.Mixed is > 0f and < 1f
                => input.Graded(new ColorTransform.Affine(affine.Matrix * Matrix4x4.CreateScale(float.Exp2(effect.Exposure))), effect.Mixed),
            Picture { Pass: var pass } => effect.Blend.Mixed(input, pass.Exposed(effect.Exposure), effect.Mixed, masks).IfNone(input),
            Layer { Pass: var pass, Backdrop: var backdrop } => effect.Blend.Radiated(
                backdrop.Bind(ground => BlendingMode.Normal.Mixed(input, ground, effect.Mixed, masks)).IfNone(input),
                pass.Exposed(effect.Exposure), effect.Mixed, masks),
            Light { Pass: var pass } => effect.Blend == BlendingMode.Normal || effect.Blend == BlendingMode.Add
                ? BlendingMode.Normal.Composite(input, pass.Exposed(effect.Exposure).Opaque, effect.Mixed, masks, AlphaComposition.Plus).WithAlpha(input)
                : effect.Blend.Composite(input, pass.Exposed(effect.Exposure).Opaque, effect.Mixed, masks, AlphaComposition.SrcAtop),
            Movement { Samples: var samples, Finish: var finish } =>
                from plane in Coverage.Plane(masks, context.Extent)
                let warped = new PixelPass.Warped(input, samples) { Share = new VaryingNumber(effect.Mixed, Coverage: plane) }
                from combined in finish.Match(
                    Some: step => step(warped).Map(finished => effect.Blend.Mixed(warped, finished.Exposed(effect.Exposure), effect.Mixed, masks).IfNone(warped)),
                    None: () => effect.Blend.Mixed(input, warped, 1f, []).IfNone(input))
                select combined,
        });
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

    private static readonly Walker s_walker = new();
    private static readonly Func<Type, Func<object, EffectNeeds>> s_walk = memoUnsafe(static (Type type) => StateShape.Of(type) switch {
        StateShape.Maybe { Inner: var inner } => inner.Read(s_walker),
        StateShape.Sequence { Element: var element } => element.Read(s_walker),
        StateShape.Record fields => fields.Read(s_walker),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Mapping => new Func<object, EffectNeeds>(static _ => None),
    });

    internal static EffectNeeds FromLeaves(object state)
        => state switch {
            Starfield field => field.CoverageNeeds,
            Coverage coverage => coverage.Needs,
            CoverageLayer layer => layer.Source.Needs,
            CoverageSource source => source.Needs,
            _ => s_walk(state.GetType())(state),
        };

    private sealed class Walker : IShapeReader<Func<object, EffectNeeds>> {
        public Func<object, EffectNeeds> Read<T>() where T : notnull {
            Seq<Func<T, EffectNeeds>> leaves = Property.Derived<T>().Choose(static property => property.Open(new Leaf<T>(property))).Strict();
            return value => value switch {
                Option<T> option => option.Map(static item => FromLeaves(item)).IfNone(None),
                Seq<T> items => items.Fold(None, static (needs, item) => needs + FromLeaves(item)),
                T held => leaves.Fold(None, (needs, read) => needs + read(held)),
                _ => None,
            };
        }
    }

    private sealed record Leaf<T>(Property<T> Property) : IShapeReader<Option<Func<T, EffectNeeds>>> where T : notnull {
        public Option<Func<T, EffectNeeds>> Read<TValue>() where TValue : notnull
            => Property is Property<T, TValue> { Write.IsSome: true } member
                && StateShape.Of<TValue>() is StateShape.Maybe or StateShape.Sequence or StateShape.Cases
                ? Some<Func<T, EffectNeeds>>(state => member.Read(state).Map(static value => FromLeaves(value)).IfNone(None))
                : Option<Func<T, EffectNeeds>>.None;
    }

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => ReferenceEquals(left, None) ? right
            : ReferenceEquals(right, None) ? left
            : new() {
                Guides = (left.Guides + right.Guides).Distinct(),
                Lights = (left.Lights + right.Lights).Distinct(),
                Owners = (left.Owners + right.Owners).Distinct(),
                Images = (left.Images + right.Images).Distinct(),
                Luts = (left.Luts + right.Luts).Distinct(),
                Subject = left.Subject || right.Subject,
                Time = left.Time || right.Time,
            };
}

[SmartEnum<string>]
public sealed partial class EffectScale {
    public static readonly EffectScale Broad = new("broad");
    public static readonly EffectScale Fine = new("fine");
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

    public EffectScale Scale { get; init; } = EffectScale.Broad;
    public Seq<string> Synonyms { get; init; }
    public bool Mixes { get; init; } = true;
    public bool Initial { get; init; }
    public Option<float> Exposure { get; init; }
    public Option<Property<Effect>> Main { get; init; }
    public Option<string> Preset { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;

    public abstract Type StateType { get; }

    public abstract Seq<(string Key, string Name, Effect Effect)> Looks { get; }

    public string Name => StateShape.Worded(Preset.IfNone(() => StateType.Name));

    public sealed override string ToString() => Name;

    public abstract Effect First { get; }

    public virtual Seq<Effect> Around(Effect effect, int count)
        => Main.IfNone(static () => Property.Of(static (Effect held) => held.Mix, static (held, mix) => held with { Mix = mix })).Across(effect, count);

    public static EffectKind<T> Of<T>(Guid id, EffectStage stage, EffectFamily family, Option<Property<Effect>> main = default) where T : class, IEffect<T>
        => new(id, stage, family, T.Default) { Main = main };

    // --- [STORED_TEXT]

    internal abstract Fin<Effect> Decoded(Guid id, JsonNode state, JsonSerializerOptions options);

    internal abstract JsonNode Encoded(Effect effect, JsonSerializerOptions options);

    private protected static JsonNode? Laid(JsonNode? first, JsonNode? stored)
        => (first, stored) switch {
            (JsonObject held, JsonObject over) when JsonNode.DeepEquals(held[Discriminator], over[Discriminator]) => new JsonObject(
                held.Select(member => KeyValuePair.Create(member.Key,
                    over.TryGetPropertyValue(member.Key, out JsonNode? value) ? Laid(member.Value, value) : member.Value?.DeepClone()))
                    .Concat(over.Where(member => !held.ContainsKey(member.Key)).Select(static member => KeyValuePair.Create(member.Key, member.Value?.DeepClone())))),
            _ => stored?.DeepClone(),
        };
}

public sealed record EffectKind<T>(Guid Id, EffectStage Stage, EffectFamily Family, T State) : EffectKind(Id, Stage, Family) where T : class, IEffect<T> {
    public override Type StateType => typeof(T);

    public override Seq<(string Key, string Name, Effect Effect)> Looks
        => T.Looks.Map<(string Key, string Name, Effect Effect)>(look => (look.Key, look.Name, Opened(Id, look.State) with {
            Exposure = (look.Exposure || Exposure).IfNone(0f),
            Blend = look.Blend,
            Where = look.Where.Layers.IsEmpty ? Where : look.Where,
            Modulation = look.Modulation,
            Motions = look.Motions,
        }));

    public override Effect First => Opened(Id, State) with { Where = Where };

    internal override Fin<Effect> Decoded(Guid id, JsonNode state, JsonSerializerOptions options)
        => Try.lift(() => Optional(Laid(JsonSerializer.SerializeToNode(State, options), state).Deserialize<T>(options))).Run()
            .Bind(static read => read.ToFin(Errors.ParseError(nameof(State))))
            .Map<Effect>(held => Opened(id, held))
            .MapFail(error => Fault.Of(ImagingReason.Malformed, Id, inner: error));

    internal override JsonNode Encoded(Effect effect, JsonSerializerOptions options) => JsonSerializer.SerializeToNode(((Effect<T>)effect).State, options) ?? new JsonObject();

    private Effect<T> Opened(Guid id, T state) => new(id, this, state) { Exposure = Exposure.IfNone(0f) };
}

public abstract record Effect(Guid Id) : IDomains<Effect> {
    public static Seq<DomainRule<Effect>> Domains { get; } = [
        DomainRule.Of(static (Effect effect) => effect.Mix, static _ => Scale.Percent),
        DomainRule.Of(static (Effect effect) => effect.Exposure, static _ => Scale.Free.Within(-10d, 10d)),
    ];

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;
    [Description("Stops of light a drawn layer gains before it joins the picture")] public float Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    [Description("Spatial variation of the contribution within the placement")]
    public Coverage Modulation { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }

    public Effect Replacing(Effect held)
        => this with {
            Id = held.Id,
            On = held.On,
            Mix = held.Mix,
            Blend = held.Blend == BlendingMode.Normal ? Blend : held.Blend,
            Where = held.Where.Layers.IsEmpty ? Where : held.Where,
            Modulation = held.Modulation.Layers.IsEmpty ? Modulation : held.Modulation,
        };

    public bool Plain => Blend == BlendingMode.Normal && !Spatial && Motions.IsEmpty;
    private protected bool Spatial => !Where.Layers.IsEmpty || !Modulation.Layers.IsEmpty;
    public bool Runs => On && Mix is not 0f;
    internal float Mixed => Kind.Mixes ? Mix : 1f;
    internal Fin<Effect> Supported => Fault.Unless((Kind.Mixes || Plain) && (Kind.Exposure.IsSome || Exposure is 0f), ImagingReason.Unsupported, Kind.Id).Map(_ => this);

    public abstract EffectKind Kind { get; }

    public abstract EffectNeeds Needs { get; }

    public abstract TResult Read<TResult>(EffectReader<TResult> reader);

    internal abstract Fin<Option<EffectStep>> Stepped(PixelPass input, EffectContext context);

    public static Property<Effect, TValue> Setting<T, TValue>(Expression<Func<T, TValue>> member) where T : class, IEffect<T> where TValue : notnull
        => Setting(Property.Of(member));

    public static Property<Effect, TValue> Setting<T, TValue>(Property<T, TValue> setting) where T : class, IEffect<T> where TValue : notnull {
        Property<Effect, TValue> lifted = setting.Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => ((Effect<T>)effect) with { State = state });
        return lifted with {
            Write = lifted.Write.Map<Func<Effect, TValue, Fin<Effect>>>(static apply => (effect, value) =>
                effect is Effect<T> ? apply(effect, value) : Fault.Of(ImagingReason.Mismatch, effect.Kind.Id)),
        };
    }
}

public abstract record EffectReader<TResult> {
    public abstract TResult Read<T>(Effect<T> effect) where T : class, IEffect<T>;
}

public sealed record Effect<T>(Guid Id, EffectKind<T> Of, T State) : Effect(Id) where T : class, IEffect<T> {
    public override EffectKind Kind => Of;

    public override EffectNeeds Needs
        => Runs
            ? State.Cons(toSeq(Motions.Bind(static motion => motion.Curve is MotionCurve.Keys { Points: var keys } ? keys.Map(static key => key.Time) : []).Distinct())
                    .Choose(time => Motions.FoldM(State, (held, motion) => motion.Moved(held, time)).As().ToOption()))
                .Fold(Where.Needs + Modulation.Needs, static (needs, state) => needs + state.Needs + EffectNeeds.FromLeaves(state))
                + Motions.Fold(EffectNeeds.None, static (needs, motion) => needs + motion.Clock.Needs)
            : EffectNeeds.None;

    public override TResult Read<TResult>(EffectReader<TResult> reader) => reader.Read(this);

    internal override Fin<Option<EffectStep>> Stepped(PixelPass input, EffectContext context)
        => from state in Motions.FoldM(State, (held, motion) => motion.Moved(held, context)).As()
           from found in state.Pass(input, context)
           from step in found.Traverse(result => result.Joined(input, this, context).Map(mixed => new EffectStep(
               this, input, result,
               ReferenceEquals(input, mixed) || (Kind.Stage == EffectStage.SceneLight && mixed is PixelPass.Point { Transform.Statistics.IsEmpty: true })
                   ? mixed : new PixelPass.Retained(mixed),
               Spatial ? context : state.After(Mixed, context)))).As()
           select step;
}
