using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public record EffectDefinition<TState>(TState Default) where TState : notnull {
    private readonly Option<TState> _start;

    public TState Start {
        get => _start.IfNone(Default);
        init => _start = Some(value);
    }

    [SupportedOSPlatform("macos")]
    [field: MaybeNull]
    public Fin<Func<TState, EffectFrame, EffectChannels<IMTLTexture>, IO<Option<IMTLCommandBuffer>>>> Gpu {
        get => field ?? Fault.Of(RhinoReason.Unsupported, typeof(TState));
        init;
    }
    public Option<Func<TState, EffectFrame, EffectChannels<Memory2D<float>>, IO<Unit>>> Cpu { get; init; }
    public Option<Preference<TState>> Saved { get; init; }
    public Func<TState, Seq<RenderChannel>> Needs { get; init; } = static _ => [];
    public Func<TState, Seq<RenderChannel.Custom>> Writes { get; init; } = static _ => [];
    public Func<TState, bool> Runs { get; init; } = static _ => true;
    public Func<TState, bool> CanSynchronize { get; init; } = static _ => true;
    public Seq<Func<RhinoDoc, StateSource<TState>, HostView.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
    [field: MaybeNull]
    public JsonTypeInfo<TState> Codec {
        get => field ?? DictionaryCodec.Info<TState>();
        init;
    }

    public string Encoded(TState state) => JsonSerializer.Serialize(state, Codec);

    public Fin<TState> Decoded(string text) => DictionaryCodec.Decoded(typeof(TState).Name, () => JsonSerializer.Deserialize(text, Codec));

    public IO<TState> Restored(Option<string> text)
        => text.Map(stored => IO.lift(() => Decoded(stored))).IfNone(() => Saved.Map(static saved => saved.Read).IfNone(() => IO.pure(Default)));
}

public sealed record EffectChannels<TPixels>(
    TPixels Read, TPixels Write, HashMap<Guid, TPixels> Guides = default, HashMap<Guid, Memory2D<byte>> CustomGuides = default, HashMap<Guid, Memory2D<byte>> CustomWrites = default);

public sealed record EffectFrame(Rectangle Region, Size Extent, PipelinePosition Position) : IProgress<double> {
    public bool Rendering { get; init; }
    public float MaxLuminance { get; init; }
    public Guid Session { get; init; }
    public Option<RhinoDoc> Document { get; init; }
    public Option<CameraView> Camera { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public Func<double, IO<Unit>> Report { get; init; } = static _ => IO.pure(unit);

    void IProgress<double>.Report(double value) => ignore(Report(value).RunSafe());
}

public sealed record PipelinePosition(PostEffectType Stage) {
    public Option<Transfer> Applied { get; init; }
    public Option<Transfer> Pending { get; init; }
    public bool Forms { get; init; } = true;

    public static Fin<PipelinePosition> Of(PostEffectType stage, Guid effect, Seq<Guid> order, Option<float> gamma, Option<Guid> toneMapper) {
        int at = order.AsSpan().IndexOf(PostEffectUuids.Gamma);
        bool applied = at >= 0 && order.AsSpan().IndexOf(effect) > at;
        return gamma.Filter(_ => at >= 0).Traverse(static exponent => Transfer.Gamma.Of(exponent).Map<Transfer>(static value => value)).As()
            .Map(encoding => new PipelinePosition(stage) {
                Applied = encoding.Filter(_ => applied),
                Pending = encoding.Filter(_ => !applied),
                Forms = stage is not PostEffectType.Early || toneMapper.Exists(id => id == PostEffectUuids.ToneMapper_Clamp && order.AsSpan().Contains(id)),
            });
    }

    // --- [STAGES]

    public EffectStage From => Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;

    public EffectStage Through => Forms ? EffectStage.Display : EffectStage.SceneLight;

    public bool Holds(Effect effect) => effect.Kind.Stage >= From && effect.Kind.Stage <= Through;

    public Fin<EffectChain> Sliced(EffectChain stack) => stack.Effects.ForAll(Holds) ? stack : EffectChain.Validated(stack.Effects.Filter(Holds).Strict(), stack.Unread);

    // --- [SIGNALS]

    public EffectContext Entered(EffectContext context)
        => Applied.Match(
            Some: signal => context with { Signal = signal, DisplayReferred = true },
            None: () => context with { DisplayReferred = Stage is PostEffectType.Late });

    public Picture Left(EffectGraph graph)
        => Applied.Match(
            Some: applied => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = applied }),
            None: () => Pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                .Fold(graph.Root, static Picture (root, gamma) => new Picture.Point(root, gamma.Decode)));
}

public sealed record StackDefinition : EffectDefinition<EffectChain> {
    public StackDefinition(EffectCatalog catalog) : base(EffectChain.Empty) {
        Catalog = catalog;
        Needs = static stack => stack.Channels;
        Runs = static stack => stack.Runs;
    }

    public EffectCatalog Catalog {
        get;
        init => (field, Start, Codec) = (value, value.Initial, value.Info);
    }

    public Func<Option<RhinoDoc>, EffectChain, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));

    [SupportedOSPlatform("macos")]
    internal static EffectDefinition<EffectChain> Effect<TSelf>() where TSelf : IDefined<StackDefinition> {
        StackDefinition definition = TSelf.Definition;
        return definition.Gpu.IsSucc ? definition : definition with {
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<Option<IMTLCommandBuffer>>>>((stack, frame, channels) =>
                definition.Run(frame.Document, stack).Bind(run => run.Encoded(frame, channels))),
        };
    }
}

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefined<EffectDefinition<EffectChain>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {
    static EffectDefinition<EffectChain> IDefined<EffectDefinition<EffectChain>>.Definition => StackDefinition.Effect<TSelf>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class StackEffect {
    public static StateSource<EffectChain> Of<TSelf>(RhinoDoc doc) where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => new(
            Read: EffectList.State<TSelf, EffectChain>(doc).Map(static stack => Seq(stack)),
            Changed: EffectList.Changed(doc).Feed,
            Write: commit => Commits.Commit(doc, commit.Name,
                    from current in EffectList.State<TSelf, EffectChain>(doc)
                    from next in IO.lift(commit.Change(current))
                    from written in Write<TSelf>(doc, next)
                    select unit, echo: true)
                .Map(unit));

    public static IO<Unit> Write<TSelf>(RhinoDoc doc, EffectChain stack, params Seq<Step<RenderSettings>> steps)
        where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => IO.lift(ListEdit.State<TSelf, EffectChain>(stack))
            .Bind(edit => RenderSettingsSource.Edit(doc, EffectList.Staged(edit) + steps));
}
