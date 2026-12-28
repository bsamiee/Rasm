using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;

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

    [Description("How far the whole chain reads around a pixel, none while one of its effects needs the whole picture. EffectChain.Settled states what its effects measure before a part is drawn")]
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
        => effects.Filter(effect => effect.Runs && !initial.Start.Solved.Find(effect.Id).Exists(static made => made.IsFail))
            .FoldM(initial, static (graph, effect) => effect.Stepped(graph.Root, graph.Supplied(effect), graph.At)
                .Map(found => found.Map(step => graph with { Steps = graph.Steps.Add(step), Root = step.Mixed, Context = step.Context }).IfNone(graph) with { Applied = graph.Applied.Add(effect) }))
            .As()
            .Map(static graph => graph with { Through = StageOf(graph.Context) });

    [Description("What is known of the picture as the next effect finds it")]
    private EffectContext Found => Context with { Surveyed = Surveyed, Swept = (key, sweep) => Start.Sweeps.Map(draw => draw(this, key, sweep)) };

    [Description("The same with what is solved for that effect")]
    private EffectContext Supplied(Effect effect) {
        EffectContext found = Found with { Depth = Context.DisplayReferred ? Start.Depth : None, Key = Named(effect), Volumes = [], Seas = [] };
        return Start.Solved.Find(effect.Id).Bind(static made => made.ToOption()).Map(made => made(found)).Fold(found, static (context, given) => context with { Volumes = given.Volumes, Seas = given.Seas });
    }

    [Description("The effects that have led here")]
    internal EffectChain Before => new(Applied, []);

    [Description("The picture of a frame as the next effect finds it, the drawn one among them")]
    internal Fin<(Picture Input, EffectContext Context)> Standing(int frame) => frame == Context.Number ? (Root, Found) : At(frame, None);

    private Func<int, UInt128> Named(Effect reader) {
        Lazy<UInt128> settled = new(() => Applied
            .Fold(Start.Settled(new XxHash128()).Optional(Start.Shot, static (digest, shot) => digest.Integer(BitConverter.DoubleToUInt64Bits(shot.Rate))), static (digest, effect) => digest.Integer(EffectChainJson.Digest(effect)))
            .Integer(reader.Named).GetCurrentHashAsUInt128());
        return frame => new XxHash128().Integer(settled.Value).Integer(frame).Integer(Start.Shot.Map(shot => shot.Key(frame)).IfNone(UInt128.Zero)).GetCurrentHashAsUInt128();
    }

    private Fin<(Picture Input, EffectContext Context)> At(int frame, Option<PixelExtent> size)
        => from shot in Start.Shot.ToFin(Fault.Of(ImagingReason.Missing, nameof(EffectContext.Shot)))
           from opened in shot.Frame(frame, size)
           from whole in Start.Overview.Filter(_ => size.IsNone).Traverse(held => shot.Frame(frame, Some(held.Context.Extent))).As()
           let start = opened.Context with {
               Overview = whole,
               Reads = Start.Reads,
               Denoiser = Start.Denoiser,
               Sweeps = size.IsSome ? None : Start.Sweeps,
               Shot = Start.Shot,
               Solved = Start.Solved,
               Images = Start.Images,
               Luts = Start.Luts,
               Clips = Start.Clips,
               Depth = size.IsSome ? None : opened.Context.Depth,
               Time = Some(NodaTime.Duration.FromSeconds(frame / shot.Rate)),
               SourceColor = Some(opened.Context.SourceColor.IfNone((opened.Input, opened.Context.Encoding))),
           }
           from graph in Stepped(new EffectGraph(start, [], opened.Input, start), Applied)
           select (graph.Root, graph.Found);

    [Description("The overview of the picture a window is drawn from, as the next effect finds it")]
    private Fin<Option<(Picture Input, EffectContext Context)>> Surveyed()
        => Start.Overview.Traverse(whole => {
            EffectContext start = whole.Context with {
                Shot = whole.Context.Shot || Start.Shot.Map(shot => shot with { Frame = (_, _) => (whole.Input, whole.Context) }),
                Solved = Start.Solved,
                Regions = whole.Context.Regions || Start.Regions,
                Images = Start.Images,
                Luts = Start.Luts,
                Clips = Start.Clips,
                Time = Start.Time,
                SourceColor = Some(whole.Context.SourceColor.IfNone((whole.Input, whole.Context.Encoding))),
            };
            return Stepped(new EffectGraph(start, [], whole.Input, start), Applied).Map(static graph => (graph.Root, graph.Found));
        }).As();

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

public sealed record EffectLut(int Size = 33, [property: Range(-24f, 16f)] float Low = -10f, [property: Range(1f, 40f)] float Span = 20f)
    : IDomains<EffectLut> {
    public static Seq<DomainRule<EffectLut>> Domains { get; } = [
        DomainRule.Of(static (EffectLut lut) => lut.Size, static lut => Scale.Count.Within(2d, lut.MaximumEdge)),
        DomainRule.Of(static (EffectLut lut) => lut.Gamut, static _ => Gamut.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Transfer, static _ => Transfer.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Format, static _ => toSeq(LutFormat.Items).Filter(static format => format.WritesShapedLattice).Strict()),
    ];

    private Option<PixelExtent> Canvas { get; init; }

    private double MaximumEdge => double.Floor(double.Cbrt(Canvas.Map(static canvas => (long)canvas.Width * canvas.Height).IfNone(PixelExtent.MaximumPixels)));

    public EffectLut BoundedBy(PixelExtent canvas) => this with { Canvas = canvas };

    public Gamut Gamut { get; init; } = Gamut.StandardRgb;
    public Transfer Transfer { get; init; } = new Transfer.Linear();
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public ColorEncoding Target => new(Gamut, Transfer);

    public LutSpace Space(Gamut working) => LutSpace.Of(working, LogCurve.Allocation(Low, Low + Span, float.Exp2(Low)));

    public IO<ColorTransform> Baked(EffectGraph graph, IRenderer renderer)
        => Space(graph.Start.Working).Baked(renderer, Size, graph.Colored, graph.Start.Working, Target);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelFrameEffects {
    extension(PixelFrame picture) {
        public IO<PixelFrame> With(IRenderer renderer, params Seq<IEffect> effects) => picture.With(renderer, EffectCatalog.Standard.Chain(effects));

        public IO<PixelFrame> With(IRenderer renderer, Fin<EffectChain> chain, Option<EffectContext> context = default) {
            ColorEncoding stated = picture.Content.Encoding.IfNone(ColorEncoding.Srgb);
            EffectContext start = context.IfNone(() => new EffectContext(picture.Extent, stated.Gamut, DisplayDevice.Srgb));
            return from effects in IO.lift(chain)
                   from graph in effects.Graph(new Picture.Point(Picture.Of(picture), stated.To(start.Encoding)), start, EffectFiles.Create())
                   let ended = graph.Context.DisplayReferred && !start.DisplayReferred ? graph.Context.Encoding : stated
                   from drawn in renderer.Rendered(graph.Root.Converted(graph.Context.Encoding, ended), picture)
                   select drawn.As(drawn.Content.Encoded(Some(ended)));
        }
    }
}
