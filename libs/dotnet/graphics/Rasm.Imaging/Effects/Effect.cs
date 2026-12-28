using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet.Units;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffect {
    internal Option<Effect> Placed(EffectCatalog catalog, Guid id);
}

public interface IEffect<TSelf> : IEffect where TSelf : class, IEffect<TSelf> {
    public static abstract TSelf Default { get; }

    public static virtual Seq<EffectLook<TSelf>> Looks {
        get {
            Seq<(string Name, object? Value)> stated = toSeq(typeof(TSelf).GetProperties(BindingFlags.Public | BindingFlags.Static)).Map(static property => (property.Name, property.GetValue(null))).Strict();
            return stated.Choose(static row => row.Value is Seq<Preset<TSelf>> presets ? Some(presets) : None).Head.Match(
                Some: static presets => presets.Map<EffectLook<TSelf>>(static preset => preset),
                None: () => stated.Choose(static row => row.Value switch {
                    EffectLook<TSelf> look => Some(look),
                    TSelf state when state != TSelf.Default => new EffectLook<TSelf>(row.Name, state),
                    _ => None,
                }));
        }
    }

    public bool Idle => false;

    public EffectNeeds Needs => EffectNeeds.FromSettings(this);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context);

    [Description("These settings where they take the place of others. A look of one part alone leaves the other parts as they were")]
    public TSelf Over(TSelf held) => this is TSelf whole ? whole : held;

    public EffectContext After(float mix, EffectContext context) => context;

    [Description("Looks at the scene from beside the camera that the effect reads at the moment of a picture. It goes without one no host gives")]
    public Seq<SceneSight> Sights(EffectContext context) => [];

    [Description("How far the effect reads around a pixel once what it measures is stated, none when it needs the whole picture")]
    public Option<EffectReach> Reach(EffectContext context) => None;

    [Description("Takes what the effect measures in all of the picture that reaches it and states it in the settings, so parts drawn on their own share it. None where nothing is left to measure")]
    public Option<Func<PixelReader, IRenderer, IO<TSelf>>> Measuring() => None;

    [Description("Setting the effect around the hue of a light, none where it acts on no hue")]
    public Option<Func<Vector3, Fin<TSelf>>> AroundHue() => None;

    Option<Effect> IEffect.Placed(EffectCatalog catalog, Guid id)
        => catalog.Kinds.Choose(kind => kind is EffectKind<TSelf> held && this is TSelf state ? Some<Effect>(held.First with { Id = id, State = state }) : None).Head;
}

public sealed record EffectLook<T>(string Key, T State) where T : class, IEffect<T> {
    public Option<string> Caption { get; init; }
    public string Name => Caption.IfNone(Key);
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public bool Logarithmic { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;
    public Varying<float> Mix { get; init; } = 1f;
    public Seq<Motion> Motions { get; init; }

    public static implicit operator EffectLook<T>(Preset<T> preset) => new(preset.Key, preset.Value) { Caption = preset.Title };
}

public closed record EffectResult {
    public sealed record Replacement(Picture Pass) : EffectResult {
        [Description("Way the planes of the scene go along with the picture, as where a glitch tears it")] public Option<Warp> Moves { get; init; }
    }

    public sealed record Layer(Picture Pass) : EffectResult {
        public Option<Picture> Backdrop { get; init; }
        [Description("Adds its light to the picture in place of covering it")] public bool AddsLight { get; init; }
    }

    public sealed record Movement(Warp Warp) : EffectResult {
        public Option<Func<Picture, Fin<Picture>>> Finish { get; init; }
    }

    public static implicit operator EffectResult(Picture pass) => new Replacement(pass);

    public static Option<EffectResult> Graded(Picture input, Option<ColorTransform> transform) => transform.Map(EffectResult (grade) => new Replacement(new Picture.Point(input, grade)));

    internal Fin<Picture> Joined(Picture input, Effect effect, EffectContext context)
        => effect.Where.Masks(input, context, effect.Mix).Bind(masks => Joined(input, effect, context, masks));

    private Fin<Picture> Joined(Picture input, Effect effect, EffectContext context, Seq<Mask> masks) {
        bool logarithmic = effect.Logarithmic && effect.Blend != BlendingMode.Normal;
        BlendingSpace space = logarithmic ? new BlendingSpace.Logarithmic(context.Working) { White = context.ReferenceWhite } : context.Blending;
        return this switch {
            Replacement { Pass: Picture.Point { Transform: ColorTransform.Affine affine } point }
                when effect.Blend == BlendingMode.Normal && masks.IsEmpty && ReferenceEquals(point.Input, input) && effect.Mixed is > 0f and < 1f
                => input.Graded(new ColorTransform.Affine(affine.Matrix * Picture.Exposure(effect.Exposure).Matrix), effect.Mixed),
            Replacement { Pass: var pass } => Mixed(input, pass.Exposed(effect.Exposure)),
            Layer { Pass: var pass, Backdrop: var backdrop, AddsLight: var lit } => Shown(effect.Blend.Layered(
                Light(backdrop.Bind(ground => BlendingMode.Normal.Mixed(input, ground, effect.Mixed, masks)).IfNone(input)),
                Light(pass.Exposed(effect.Exposure)), effect.Mixed, masks, space, lit)),
            Movement { Warp: var warp, Finish: var finish } =>
                from placed in effect.Blend == BlendingMode.Normal || finish.IsSome ? Placed(warp, masks, effect, context) : warp
                let warped = input.Through(placed with { Taps = context.Live ? warp.Taps : int.Max(warp.Taps, 256) })
                from combined in finish.Match(
                    Some: step => step(warped).Map(finished => Mixed(warped, finished.Exposed(effect.Exposure))),
                    None: () => effect.Blend == BlendingMode.Normal ? warped : Mixed(input, warped))
                select combined,
        };

        Picture Light(Picture picture) => logarithmic ? context.Decoded(picture) : picture;

        Picture Shown(Picture picture) => logarithmic ? context.Encoded(picture) : picture;

        Picture Mixed(Picture under, Picture over) => effect.Blend.Mixed(Light(under), Light(over), effect.Mixed, masks, space).Map(Shown).IfNone(under);
    }

    [Description("Way the planes of the scene follow the picture. None where it still shows them in place")]
    internal Fin<Option<Warp>> Followed(Picture input, Effect effect, EffectContext context)
        => (this switch {
            Movement { Finish.IsSome: true, Warp: var warp } => Some(warp),
            Movement { Warp: var warp } when effect.Blend == BlendingMode.Normal => Some(warp),
            Replacement { Moves: var moves } when effect.Blend == BlendingMode.Normal => moves,
            Replacement or Layer or Movement => None,
        }).Traverse(warp => effect.Where.Masks(input, context, effect.Mix).Bind(masks => Placed(warp, masks, effect, context))).As();

    private static Fin<Warp> Placed(Warp warp, Seq<Mask> masks, Effect effect, EffectContext context)
        => Coverage.Plane(masks, context.Extent).Map(plane => warp.Shared(new VaryingNumber(effect.Mixed, Coverage: plane)));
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

public abstract record EffectKind([property: Description("Name of the kind in a saved chain, which also sets its random patterns")] string Key, EffectStage Stage, EffectFamily Family) {
    private const string Discriminator = "$type";
    private static readonly Property<Effect> s_mix = Property.Of(static (Effect held) => held.Mix.Value);

    [Description("Works on single pixels, so only a picture at its full size shows it")] public bool Fine { get; init; }
    public Seq<string> Synonyms { get; init; }
    public bool Mixes { get; init; } = true;
    public bool Initial { get; init; }
    public Option<float> Exposure { get; init; }
    public Option<Property<Effect>> Main { get; init; }
    [Description("Settings a person moves first, where the others are for those who know the subject")] public Seq<Property<Effect>> Controls { get; init; }
    public Option<string> Preset { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;

    public abstract Type StateType { get; }

    public abstract Seq<(string Key, string Name, Effect Effect)> Looks { get; }

    public string Name => StateShape.Worded(Preset.IfNone(() => StateType.Name));

    public Seq<string> SearchTerms => Seq(Name, Family.Caption) + Synonyms;

    public sealed override string ToString() => Name;

    public abstract Effect First { get; }

    internal uint Stream => HashSeed.Named(Key);

    private protected Guid FirstId => new(XxHash128.Hash(Encoding.UTF8.GetBytes(Key)), bigEndian: true);

    [Description("Setting that says how strong the effect is, its own main one or how far it mixes in. None for a kind that has neither")]
    public Option<Property<Effect>> Strength => Main || Some(s_mix).Filter(_ => Mixes);

    public virtual Seq<Effect> Around(Effect effect, int count) => Main.IfNone(s_mix).Across(effect, count);

    public static EffectKind<T> Of<T>(string key, EffectStage stage, EffectFamily family, Option<Property<Effect>> main = default) where T : class, IEffect<T>
        => new(key, stage, family, T.Default) { Main = main };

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

public sealed record EffectKind<T>(string Key, EffectStage Stage, EffectFamily Family, T State) : EffectKind(Key, Stage, Family) where T : class, IEffect<T> {
    public override Type StateType => typeof(T);

    public override Seq<(string Key, string Name, Effect Effect)> Looks
        => T.Looks.Map<(string Key, string Name, Effect Effect)>(look => (look.Key, look.Name, Opened(FirstId, look.State) with {
            Exposure = (look.Exposure || Exposure).IfNone(0f),
            Blend = look.Blend,
            Logarithmic = look.Logarithmic,
            Where = look.Where.Layers.IsEmpty ? Where : look.Where,
            Mix = look.Mix,
            Motions = look.Motions,
        }));

    public override Effect<T> First => Opened(FirstId, State) with { Where = Where };

    internal override Fin<Effect> Decoded(Guid id, JsonNode state, JsonSerializerOptions options)
        => Try.lift(() => Optional(Laid(JsonSerializer.SerializeToNode(State, options), state).Deserialize<T>(options))).Run()
            .Bind(static read => read.ToFin(Errors.ParseError(nameof(State))))
            .Map<Effect>(held => Opened(id, held))
            .MapFail(error => Fault.Of(ImagingReason.Malformed, Key, inner: error));

    internal override JsonNode Encoded(Effect effect, JsonSerializerOptions options) => JsonSerializer.SerializeToNode(((Effect<T>)effect).State, options) ?? new JsonObject();

    private Effect<T> Opened(Guid id, T state) => new(id, this, state) { Exposure = Exposure.IfNone(0f) };
}

public abstract record Effect(Guid Id) {
    private sealed record StateSettings : EffectReader<Seq<Property<Effect>>> {
        public override Seq<Property<Effect>> Read<T>(Effect<T> effect)
            => Property.Derived(effect.State).Map(static property => property.Under<Effect>(
                static held => held is Effect<T> typed ? Some(typed.State) : None,
                static (held, state) => held is Effect<T> typed ? typed with { State = state } : Fault.Of(ImagingReason.Mismatch, held.Id))).Strict();
    }

    private sealed record WholeState : EffectReader<Property<Effect>> {
        public override Property<Effect> Read<T>(Effect<T> effect) => Setting(Property.Of<T, T>([]));
    }

    public bool On { get; init; } = true;
    [Unit(RatioUnit.DecimalFraction)] public Varying<float> Mix { get; init; } = 1f;
    [Description("Stops of light a drawn layer gains before it joins the picture")][Range(-10d, 10d)] public float Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public bool Logarithmic { get; init; }
    public Coverage Where { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }

    private protected abstract Effect Over(Effect held);

    public Effect Replacing(Effect held)
        => Over(held) with {
            Id = held.Id,
            On = held.On,
            Mix = held.Mix.Follows.IsNone ? Mix.Map(_ => held.Mix.Value) : held.Mix,
            Blend = held.Blend == BlendingMode.Normal ? Blend : held.Blend,
            Logarithmic = held.Logarithmic || Logarithmic,
            Where = held.Where.Layers.IsEmpty ? Where : held.Where,
        };

    public bool Plain => Blend == BlendingMode.Normal && !Spatial && Motions.IsEmpty;
    private protected bool Spatial => !Where.Layers.IsEmpty || Mix.Follows.IsSome;
    public bool Runs => On && Mix.Value is not 0f;
    internal float Mixed => Kind.Mixes ? Mix.Value : 1f;
    internal Fin<Effect> Supported => Fault.Unless((Kind.Mixes || Plain) && (Kind.Exposure.IsSome || Exposure is 0f) && Mix.Least is >= 0f, ImagingReason.Unsupported, Kind.Key).Map(_ => this);

    private static readonly Seq<Property<Effect>> s_settings = [
        Property.Of(static (Effect state) => state.On),
        Property.Of(static (Effect state) => state.Mix.Value),
        Property.Of(static (Effect state) => state.Mix.Follows),
        Property.Of(static (Effect state) => state.Mix.Least),
        Property.Of(static (Effect state) => state.Exposure),
        Property.Of(static (Effect state) => state.Blend),
        Property.Of(static (Effect state) => state.Logarithmic),
        Property.Of(static (Effect state) => state.Where),
        Property.Of(static (Effect state) => state.Motions),
    ];

    [System.Text.Json.Serialization.JsonIgnore]
    public Seq<Property<Effect>> Settings => s_settings + Read(new StateSettings());

    internal Seq<Property<Effect>> Compared(Effect other) => Kind == other.Kind ? s_settings.Add(Read(new WholeState())) : s_settings;

    public abstract EffectKind Kind { get; }

    [Description("Names what the effect draws at all times, whatever share of it is mixed in and where")]
    internal UInt128 Named => EffectChainJson.Digest(this with { Mix = 1f, Exposure = 0f, Blend = BlendingMode.Normal, Logarithmic = false, Where = Coverage.Whole });

    public abstract EffectNeeds Needs { get; }

    internal abstract Seq<SceneSight> Sights(EffectContext context);

    public abstract TResult Read<TResult>(EffectReader<TResult> reader);

    public abstract Option<Func<Vector3, Fin<Effect>>> AroundHue();

    internal abstract Option<Func<PixelReader, IRenderer, IO<Effect>>> Measuring();

    private protected Option<EffectReach> PlaceReach(EffectContext context)
        => Where.Cons(Mix.Follows.ToSeq()).Traverse(place => place.Reach(context)).As().Map(static reaches => reaches.Fold(new EffectReach(0), static (held, reach) => held | reach));

    internal abstract Fin<Option<EffectStep>> Stepped(Picture input, EffectContext context, Func<int, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> ahead);

    public static Property<Effect, TValue> Setting<T, TValue>(Expression<Func<T, TValue>> member) where T : class, IEffect<T> where TValue : notnull
        => Setting(Property.Of(member));

    public static Property<Effect, TValue> Setting<T, TValue>(Property<T, TValue> setting) where T : class, IEffect<T> where TValue : notnull {
        Property<Effect, TValue> lifted = setting.Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => ((Effect<T>)effect) with { State = state });
        return lifted with {
            Write = lifted.Write.Map<Func<Effect, TValue, Fin<Effect>>>(static apply => (effect, value) =>
                effect is Effect<T> ? apply(effect, value) : Fault.Of(ImagingReason.Mismatch, effect.Kind.Key)),
        };
    }
}

public abstract record EffectReader<TResult> {
    public abstract TResult Read<T>(Effect<T> effect) where T : class, IEffect<T>;
}

public sealed record Effect<T>(Guid Id, EffectKind<T> Of, T State) : Effect(Id) where T : class, IEffect<T> {
    public override EffectKind Kind => Of;

    private protected override Effect Over(Effect held) => held is Effect<T> same ? this with { State = State.Over(same.State) } : this;

    public override EffectNeeds Needs
        => Runs
            ? State.Cons(toSeq(Motions.Bind(static motion => motion.Curve is MotionCurve.Keys { Points: var keys } ? keys.Map(static key => key.Time) : []).Distinct())
                    .Choose(time => Motions.FoldM(State, (held, motion) => motion.Moved(held, time)).As().ToOption()))
                .Fold(Where.Needs + Mix.Needs, static (needs, state) => state.Idle ? needs : needs + state.Needs)
                + Motions.Fold(EffectNeeds.None, static (needs, motion) => needs + motion.Clock.Needs)
            : EffectNeeds.None;

    internal override Seq<SceneSight> Sights(EffectContext context)
        => Runs ? Motions.FoldM(State, (held, motion) => motion.Moved(held, context)).As().Map(state => state.Idle ? [] : state.Sights(context)).IfFail(Seq<SceneSight>()) : [];

    public override TResult Read<TResult>(EffectReader<TResult> reader) => reader.Read(this);

    public override Option<Func<Vector3, Fin<Effect>>> AroundHue()
        => State.AroundHue().Map<Func<Vector3, Fin<Effect>>>(around => light =>
            Fault.Unless(HueRange.HasHue(light), ImagingReason.Range, light).Bind(_ => around(light)).Map(Effect (state) => this with { State = state }));

    internal override Option<Func<PixelReader, IRenderer, IO<Effect>>> Measuring()
        => Runs && !State.Idle
            ? State.Measuring().Map<Func<PixelReader, IRenderer, IO<Effect>>>(measuring => (picture, renderer) => measuring(picture, renderer).Map(Effect (state) => this with { State = state }))
            : None;

    internal override Fin<Option<EffectStep>> Stepped(Picture input, EffectContext context, Func<int, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> ahead)
        => from state in Motions.FoldM(State, (held, motion) => motion.Moved(held, context)).As()
           let drawing = Reading(context, context.Key, ahead)
           from found in state.Idle ? Option<EffectResult>.None
               : Domain.Admitted(state).MapFail(error => Fault.Of(ImagingReason.Range, Kind.Key, inner: error)).Bind(admitted => admitted.Pass(input, drawing))
           from step in found.Traverse(result => (result.Joined(input, this, drawing), result.Followed(input, this, drawing)).Apply((mixed, moved) => new EffectStep(
               this, input, result,
               ReferenceEquals(input, mixed) || (Kind.Stage == EffectStage.SceneLight && mixed is Picture.Point { Transform.Statistics.IsEmpty: true })
                   ? mixed : new Picture.Retained(mixed),
               moved.Fold(Spatial ? context : state.After(Mixed, context), static (after, warp) => after.Moved(warp))) {
               Reach = (result is EffectResult.Replacement { Pass: Picture.Point { Transform.Statistics.IsEmpty: true } point } && ReferenceEquals(point.Input, input)
                   ? new EffectReach(0) : state.Reach(drawing)).Bind(reach => PlaceReach(drawing).Map(place => reach | place)),
           })).As()
           select step;

    [Description("What is known of a frame as this effect reads it. From one frame of the shot it reaches every other, at the same size unless it asks for another")]
    private EffectContext Reading(EffectContext held, Func<int, UInt128> key, Func<int, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> ahead)
        => held with {
            Stream = Of.Stream,
            Key = key,
            Alone = (() => Named, time => Motions.FoldM(State, (state, motion) => motion.Moved(state, held with { Time = Some(time) })).As().Map(IEffect (moved) => moved)),
            Ahead = (frame, size) =>
                from found in ahead(frame, size)
                from moved in Motions.FoldM(State, (state, motion) => motion.Moved(state, found.Context)).As()
                select (State: (IEffect)moved, found.Input, Context: Reading(found.Context, key, (other, asked) => ahead(other, asked || size))),
        };
}
