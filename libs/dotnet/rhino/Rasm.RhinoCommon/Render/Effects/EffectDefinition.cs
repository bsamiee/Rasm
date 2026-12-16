using System.Drawing;
using System.Runtime.Versioning;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectDefinition<TState>(TState Default) where TState : notnull {
    [SupportedOSPlatform("macos")]
    public Option<GpuEffect<TState>> Gpu { get; init; }
    public Option<Func<TState, EffectFrame<Memory2D<float>>, IO<Unit>>> Cpu { get; init; }
    public Option<Preference<TState>> Saved { get; init; }
    public Func<TState, Seq<RenderChannel>> Needs { get; init; } = static _ => [];
    public Func<TState, Seq<RenderChannel.Custom>> Writes { get; init; } = static _ => [];
    public Func<TState, bool> Runs { get; init; } = static _ => true;
    public Func<TState, bool> CanSynchronize { get; init; } = static _ => true;
    public Seq<Func<RhinoDoc, StateSource<TState>, HostView.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public JsonTypeInfo<TState> Codec { get; init; } = DictionaryCodec.Info<TState>();
}

[SupportedOSPlatform("macos")]
public sealed record GpuEffect<TState>(Func<TState, EffectFrame<IMTLTexture>, IO<IMTLCommandBuffer>> Encode) where TState : notnull;

public sealed record EffectFrame<TPixels>(Rectangle Region, Size Extent, TPixels Read, TPixels Write) {
    public HashMap<Guid, TPixels> Guides { get; init; }
    public HashMap<Guid, Memory2D<byte>> CustomGuides { get; init; }
    public HashMap<Guid, Memory2D<byte>> CustomWrites { get; init; }
    public bool Rendering { get; init; }
    public float MaxLuminance { get; init; }
    public Guid Session { get; init; }
    public Option<RhinoDoc> Document { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public Func<double, IO<Unit>> Report { get; init; } = static _ => IO.pure(unit);
}
