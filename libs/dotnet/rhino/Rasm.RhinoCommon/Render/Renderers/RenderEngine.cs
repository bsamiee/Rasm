using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.Render.PostEffects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record EffectGate {
    public sealed record Always : EffectGate;
    public sealed record PerPass : EffectGate;
    public sealed record When(Func<Guid, IO<bool>> Ready) : EffectGate;
}

public sealed record ChannelPlan(Seq<RenderChannel> Filled, Seq<Guid> Unfilled) {
    public bool Fills(Guid channel) => Filled.Exists(held => held.Ids.Exists(id => id == channel));

    public static ChannelPlan Of(Seq<RenderChannel> declared, HashSet<Guid> requested, Option<RenderChannel> initial, bool hostWires) {
        HashSet<Guid> supported = toHashSet(declared.Add(RenderChannel.Rgba).Bind(static channel => channel.Ids));
        HashSet<Guid> wanted = initial.Fold(requested, static (ids, shown) => ids.TryAdd(shown.Id));
        Seq<RenderChannel> filled = toSeq((RenderChannel.Standards.Map(static RenderChannel (standard) => standard) + declared).DistinctBy(static channel => channel.Id))
            .Filter(channel => wanted.Contains(channel.Id) && !(hostWires && channel.Wireframe) && channel.CoveredBy(supported)).Strict();
        HashSet<Guid> covered = toHashSet(filled.Bind(static channel => channel.Ids)
            + RenderChannel.Standards.Filter(channel => hostWires && channel.Wireframe).Map(static channel => channel.Id));
        return new(filled, toSeq(requested).Filter(id => !covered.Contains(id)).Strict());
    }

    internal static IO<ChannelPlan> Applied(RenderFrame frame, Seq<RenderChannel> declared, Option<RenderChannel> initial, bool hostWires)
        => from requested in frame.RequestedChannels
           let plan = Of(declared, requested, initial, hostWires)
           from added in frame.Add(plan.Filled)
           select plan;
}

public closed record RenderTarget {
    public sealed record Window(RenderStart Start, bool Preview) : RenderTarget {
        public Option<Size> Quiet { get; init; }
        public Option<CameraView> Previous { get; init; }
    }

    public sealed record Viewport(Guid Id, Option<DisplayPipelineAttributes> Attributes, bool ForCapture) : RenderTarget;
}

public sealed record EngineStart(RhinoDoc Document, RenderTarget Target, CameraView Camera, RenderFrame Frame, ChannelPlan Channels, SceneQueue Scene) {
    public required Func<string, IO<Unit>> Status { get; init; }
    public required IO<Unit> Restart { get; init; }
}

public sealed record RenderWork(Func<RenderPass, IO<PassOutcome>> Pass) {
    public Option<int> Passes { get; init; }
    public Option<Size> Area { get; init; }
    public EffectGate Effects { get; init; } = new EffectGate.Always();
    public Option<Func<bool, IO<Unit>>> Paused { get; init; }
    public ViewportHooks Viewport { get; init; } = new();

    internal Fin<Unit> Valid
        => Fault.Unless(Passes.ForAll(static passes => passes > 0) && Area.ForAll(static area => area is { Width: > 0, Height: > 0 }), RhinoReason.OutOfRange, (Passes, Area));
}

public sealed record RenderEngine(LocalizeStringPair Caption, Seq<RenderChannel> Channels, TimeProvider Clock, Func<EngineStart, IO<RenderWork>> Open) {
    public bool HostWireframe { get; init; }
    public Option<RenderChannel> InitialChannel { get; init; }
    public Option<int> ConfirmationSeconds { get; init; }
    public QueuePolicy Scene { get; init; } = QueuePolicy.Render;
    public Func<CameraView, CameraView, bool> KeepsHistory { get; init; } = PassState.Overlap;
    public Option<ViewportMode> Viewport { get; init; }

    internal Seq<RenderChannel> RenderChannels => toSeq((Channels + InitialChannel.ToSeq()).DistinctBy(static channel => channel.Id));

    internal Seq<Guid> SupportedChannels => RenderChannels.Bind(static channel => channel.ComponentIds).Distinct();
}
