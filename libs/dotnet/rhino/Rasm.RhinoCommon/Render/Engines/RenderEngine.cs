using System.Drawing;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EffectGate {
    public sealed record Always : EffectGate;

    public sealed record PerPass : EffectGate;

    public sealed record When(Func<Guid, IO<bool>> Ready) : EffectGate;
}

public closed record RenderReport {
    public sealed record Pass(int Number, int Of) : RenderReport;

    public sealed record Portion(double Done) : RenderReport;

    public sealed record Status(string Text) : RenderReport;
}

public sealed record RenderWork(IO<Unit> Render) {
    public EffectGate Effects { get; init; } = new EffectGate.Always();
    public Option<(IO<Unit> Hold, IO<Unit> Resume)> Pause { get; init; }
}

public sealed record ChannelPlan(Seq<RenderChannel> Filled, Seq<Guid> Unfilled) {
    public bool Fills(Guid channel) => Filled.Exists(held => held.Ids.Contains(channel));

    public static ChannelPlan Of(Seq<RenderChannel> declared, HashSet<Guid> requested, Option<RenderChannel> initial, bool hostWires) {
        HashSet<Guid> supported = toHashSet(declared.Add(RenderChannel.Rgba).Bind(static channel => channel.Ids));
        HashSet<Guid> wanted = initial.Fold(requested, static (ids, shown) => ids.TryAdd(shown.Id));
        Seq<RenderChannel> filled = toSeq((RenderChannel.Standards.Map(static RenderChannel (standard) => standard) + declared).DistinctBy(static channel => channel.Id))
            .Filter(channel => wanted.Contains(channel.Id) && !(hostWires && channel.Wireframe)
                && (supported.Contains(channel.Id) || channel.ComponentIds is { IsEmpty: false } ids && ids.ForAll(supported.Contains))).Strict();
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

public sealed record DecalEditor(Seq<NamedValue> Defaults, Func<Seq<NamedValue>, IO<Seq<NamedValue>>> Edit);

public sealed record EngineStart(RhinoDoc Document, RenderStart Start, bool Preview, RenderFrame Frame, CameraView Camera, SceneFeed Feed) {
    public Option<Size> Quiet { get; init; }
    public required ChannelPlan Channels { get; init; }
    public required Func<RenderReport, IO<Unit>> Report { get; init; }
}

public sealed record RenderEngine(LocalizeStringPair Caption, Seq<RenderChannel> Channels, Func<EngineStart, IO<RenderWork>> Open) {

    // --- [ROWS]

    public bool HostWireframe { get; init; }
    public FeedPolicy Feed { get; init; } = FeedPolicy.Render;
    public Option<RenderChannel> InitialChannel { get; init; }
    public Seq<ContentSerializer> Serializers { get; init; }
    public Option<DecalEditor> Decals { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> AssignMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> EditMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> CreateMaterial { get; init; }
    public IO<Unit> Entered { get; init; } = IO.pure(unit);
    public IO<Unit> Left { get; init; } = IO.pure(unit);
    public Func<Seq<FileType>, Seq<FileType>> OutputTypes { get; init; } = identity;
    public Func<RenderContent, bool> Choosable { get; init; } = static _ => true;
    public Option<int> ConfirmationSeconds { get; init; }

    // --- [CHANNELS]

    internal Seq<RenderChannel> RenderChannels => toSeq((Channels + InitialChannel.ToSeq()).DistinctBy(static channel => channel.Id));

    internal Seq<Guid> SupportedChannels => RenderChannels.Bind(static channel => channel.ComponentIds).Distinct();
}
