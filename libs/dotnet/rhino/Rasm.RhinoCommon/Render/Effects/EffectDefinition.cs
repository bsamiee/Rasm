using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Runtime.Versioning;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectDefinition<TState>(TState Default) where TState : notnull {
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
}

public sealed record EffectChannels<TPixels>(
    TPixels Read, TPixels Write, HashMap<Guid, TPixels> Guides = default, HashMap<Guid, Memory2D<byte>> CustomGuides = default, HashMap<Guid, Memory2D<byte>> CustomWrites = default);

public sealed record EffectFrame(Rectangle Region, Size Extent, PipelinePosition Position) {
    public bool Rendering { get; init; }
    public float MaxLuminance { get; init; }
    public Guid Session { get; init; }
    public Option<RhinoDoc> Document { get; init; }
    public Option<CameraView> Camera { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public Func<double, IO<Unit>> Report { get; init; } = static _ => IO.pure(unit);
}
