using System.ComponentModel;
using System.IO.Hashing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectStep(Effect Effect, Picture Input, EffectResult Result, Picture Mixed, EffectContext Context) {
    [Description("How far the step reads around a pixel, none when it needs the whole picture")]
    public Option<EffectReach> Reach { get; internal init; }

    internal Option<ColorTransform> PointColor
        => Effect.Plain && Result is EffectResult.Replacement { Pass: Picture.Point point } && ReferenceEquals(point.Input, Input) && point.Transform.Statistics.IsEmpty
            ? Some(point.Transform)
            : None;

    public Option<ColorTransform> Color => PointColor.Map(color => Effect.Exposure is 0f ? color : ColorTransform.Of([color, Picture.Exposure(Effect.Exposure)]));
}

public sealed record EffectGraph(EffectContext Start, Seq<EffectStep> Steps, Picture Root, EffectContext Context) {
    public EffectStage Through { get; init; } = EffectStage.Display;

    internal Seq<Effect> Chain { get; init; }

    internal Seq<Effect> Applied { get; init; }

    public Seq<(ColorTransform Color, float Mix)> Colors => Steps.Filter(IsWithin).Choose(static step => step.Color.Map(color => (Color: color, Mix: step.Effect.Mixed)));

    public Seq<Effect> Omitted {
        get {
            FrozenSet<Guid> included = Steps.Filter(IsWithin).Filter(static step => step.PointColor.IsSome).Map(static step => step.Effect.Id).ToFrozenSet();
            return All.Filter(effect => effect.Runs && !included.Contains(effect.Id));
        }
    }

    [Description("How far the whole chain reads around a pixel, none while one of its effects needs the whole picture")]
    public Option<EffectReach> Reach => Steps.Traverse(static step => step.Reach).As().Map(static reaches => reaches.Fold(new EffectReach(0), static (sum, reach) => sum + reach));

    [Description("Effects that need the whole picture and keep the chain from being drawn in windows")]
    public Seq<Effect> Unbounded => Steps.Filter(static step => step.Reach.IsNone).Map(static step => step.Effect);

    public Picture Colored(Picture input) => Colors.Fold(input, static (held, step) => held.Graded(step.Color, step.Mix));

    public Fin<EffectGraph> Until(Guid effect) {
        Seq<Effect> all = All;
        return IndexOf(all, held => held.Id == effect).ToFin(Fault.Of(ImagingReason.Missing, effect)).Map(index => {
            Seq<Effect> kept = all.Take(index + 1).Strict();
            ImmutableHashSet<Guid> ids = [.. kept.Map(static item => item.Id)];
            return Prefix(Steps.TakeWhile(step => ids.Contains(step.Effect.Id)).Strict(), kept);
        });
    }

    public Fin<EffectGraph> AtStage(EffectStage stage) {
        Seq<Effect> kept = All.Filter(effect => effect.Kind.Stage == stage).Strict();
        return Steps.ForAll(step => step.Effect.Kind.Stage == stage)
            ? this with { Chain = kept }
            : stage == EffectStage.Display && !Start.DisplayReferred
                ? Stepped(Prefix([], kept), All.Filter(static effect => effect.Kind.Stage == EffectStage.Formation)).Bind(prior => {
                    EffectContext formed = prior.Context with { Depth = Start.Depth };
                    return Stepped(new EffectGraph(formed, [], prior.Root, formed) { Chain = kept, Applied = prior.Applied }, kept);
                })
                : Stepped(Prefix([], kept), kept);
    }

    public Fin<EffectGraph> Without(Guid effect) {
        Seq<Effect> all = All;
        return IndexOf(all, held => held.Id == effect).ToFin(Fault.Of(ImagingReason.Missing, effect)).Bind(index => {
            Seq<Effect> remaining = (all.Take(index) + all.Skip(index + 1)).Strict();
            return IndexOf(Steps, step => step.Effect.Id == effect).Match(
                Some: at => Stepped(Prefix(Steps.Take(at).Strict(), remaining), all.Skip(index + 1)),
                None: () => this with { Chain = remaining });
        });
    }

    internal static Fin<EffectGraph> Stepped(EffectGraph initial, Seq<Effect> effects)
        => effects.Filter(static effect => effect.Runs)
            .FoldM(initial, static (graph, effect) => effect.Stepped(graph.Root, graph.Context with { Depth = graph.Context.DisplayReferred ? graph.Start.Depth : None, Key = graph.Named(effect) }, graph.At)
                .Map(found => found.Map(step => graph with { Steps = graph.Steps.Add(step), Root = step.Mixed, Context = step.Context }).IfNone(graph) with { Applied = graph.Applied.Add(effect) }))
            .As()
            .Map(static graph => graph with { Through = StageOf(graph.Context) });

    private Func<int, UInt128> Named(Effect reader) {
        Lazy<UInt128> settled = new(() => (Applied + Seq(reader with { Mix = 1f, Exposure = 0f, Blend = BlendingMode.Normal, Where = Coverage.Whole }))
            .Fold(Start.Settled(new XxHash128()).Optional(Start.Shot, static (digest, shot) => digest.Integer(BitConverter.DoubleToUInt64Bits(shot.Rate))), static (digest, effect) => digest.Integer(EffectChainJson.Digest(effect))).GetCurrentHashAsUInt128());
        return frame => new XxHash128().Integer(settled.Value).Integer(frame).Integer(Start.Shot.Map(shot => shot.Key(frame)).IfNone(UInt128.Zero)).GetCurrentHashAsUInt128();
    }

    private Fin<(Picture Input, EffectContext Context)> At(int frame, Option<PixelExtent> size)
        => from shot in Start.Shot.ToFin(Fault.Of(ImagingReason.Missing, nameof(EffectContext.Shot)))
           from opened in shot.Frame(frame, size)
           let start = opened.Context with {
               Shot = Start.Shot,
               Images = Start.Images,
               Luts = Start.Luts,
               Clips = Start.Clips,
               Depth = size.IsSome ? None : opened.Context.Depth,
               Time = Some(NodaTime.Duration.FromSeconds(frame / shot.Rate)),
               SourceColor = Some(opened.Context.SourceColor.IfNone((opened.Input, opened.Context.Encoding))),
           }
           from graph in Stepped(new EffectGraph(start, [], opened.Input, start), Applied)
           select (graph.Root, graph.Context);

    private Seq<Effect> All => Chain.IsEmpty ? Steps.Map(static step => step.Effect) : Chain;

    private bool IsWithin(EffectStep step) => step.Effect.Kind.Stage <= Through;

    private EffectGraph Prefix(Seq<EffectStep> steps, Seq<Effect> chain)
        => steps.Last.Match(
            Some: last => this with {
                Steps = steps,
                Root = last.Mixed,
                Context = last.Context,
                Through = StageOf(last.Context),
                Chain = chain,
                Applied = Applied.TakeWhile(effect => effect.Id != last.Effect.Id).Add(last.Effect).Strict(),
            },
            None: () => this with { Steps = [], Root = Steps.Head.Map(static step => step.Input).IfNone(Root), Context = Start, Through = StageOf(Start), Chain = chain, Applied = [] });

    private static EffectStage StageOf(EffectContext context) => context.DisplayReferred ? EffectStage.Display : EffectStage.SceneLight;

    private static Option<int> IndexOf<T>(Seq<T> items, Func<T, bool> match)
        => items.Map(static (item, index) => (Item: item, Index: index)).Find(entry => match(entry.Item)).Map(static entry => entry.Index);
}
