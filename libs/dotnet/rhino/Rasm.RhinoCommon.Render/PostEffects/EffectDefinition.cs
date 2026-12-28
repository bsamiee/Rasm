using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Runtime.Versioning;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What an effect of Rhino's render window draws, reads and shows a person. Its state is saved with the document")]
public sealed record EffectDefinition<TState>(TState Default) where TState : notnull {
    private readonly Option<TState> _start;

    public TState Start {
        get => _start.IfNone(Default);
        init => _start = Some(value);
    }

    [Description("Draws on the GPU, finishes before it answers, and answers whether it drew")]
    [SupportedOSPlatform("macos")]
    [field: MaybeNull]
    public Fin<Func<TState, EffectFrame, EffectChannels<IMTLTexture>, IO<bool>>> Gpu {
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
    public Option<string> Help { get; init; }
    [field: MaybeNull]
    public JsonTypeInfo<TState> Codec {
        get => field ?? RhinoJson.Info<TState>();
        init;
    }

    public string Encoded(TState state) => JsonSerializer.Serialize(state, Codec);

    public Fin<TState> Decoded(string text) => RhinoJson.Decoded(typeof(TState).Name, () => JsonSerializer.Deserialize(text, Codec));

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

    [Description("Commits a command buffer unless it is committed already, waits for it, and refuses one the GPU gave up on")]
    [SupportedOSPlatform("macos")]
    public IO<bool> Finished(IMTLCommandBuffer command)
        => IO.lift(() => {
            using NSAutoreleasePool pool = new();
            ignore(command.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued ? fun(command.Commit)() : unit);
            command.WaitUntilCompleted();
            return Fault.Unless(command.Status is MTLCommandBufferStatus.Completed, RhinoReason.Unfinished,
                (Session, command.Status, Optional(command.Error).Map(static error => error.LocalizedDescription))).Map(static _ => true);
        });
}

public sealed record PipelinePosition(PostEffectType Stage) {
    [Description("Gamma the pixels hold already")] public Option<float> Applied { get; init; }
    [Description("Gamma an effect after this one applies")] public Option<float> Pending { get; init; }
    [Description("Tone mapper that runs in the pipeline")] public Option<Guid> ToneMapper { get; init; }

    public static Fin<PipelinePosition> Of(PostEffectType stage, Guid effect, Seq<Guid> order, Option<float> gamma, Option<Guid> toneMapper) {
        int at = order.AsSpan().IndexOf(PostEffectUuids.Gamma);
        bool applied = at >= 0 && order.AsSpan().IndexOf(effect) > at;
        Option<float> running = gamma.Filter(_ => at >= 0);
        return Fault.Unless(running.ForAll(static exponent => exponent is > 0f and < float.PositiveInfinity), RhinoReason.OutOfRange, gamma)
            .Map(_ => new PipelinePosition(stage) {
                Applied = running.Filter(_ => applied),
                Pending = running.Filter(_ => !applied),
                ToneMapper = toneMapper.Filter(id => order.AsSpan().Contains(id)),
            });
    }
}
