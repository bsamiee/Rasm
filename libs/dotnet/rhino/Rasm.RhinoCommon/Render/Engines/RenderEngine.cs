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

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MaterialButton {
    public static readonly MaterialButton Assign = new();
    public static readonly MaterialButton Edit = new();
    public static readonly MaterialButton Create = new();
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderPause(IO<Unit> Hold, IO<Unit> Resume);

public sealed record RenderWork(IO<Unit> Render) {
    public Option<Func<Guid, IO<bool>>> Ready { get; init; }
    public Option<RenderPause> Pause { get; init; }
}

public sealed record DecalEditor(Seq<NamedValue> Defaults, Func<Seq<NamedValue>, IO<Seq<NamedValue>>> Edit);

public sealed record EngineStart(RhinoDoc Document, RenderStart Start, bool Preview, RenderFrame Frame, CameraView Camera, SceneFeed Feed) {
    public Option<Size> Quiet { get; init; }
}

public sealed record RenderEngine(LocalizeStringPair Caption, Seq<RenderChannel> Channels, Func<EngineStart, IO<RenderWork>> Open) {

    // --- [ROWS]

    public bool HostWireframe { get; init; }
    public FeedPolicy Feed { get; init; } = FeedPolicy.Render;
    public Option<RenderChannel> InitialChannel { get; init; }
    public Seq<ContentSerializer> Serializers { get; init; }
    public Option<DecalEditor> Decals { get; init; }
    public HashMap<MaterialButton, Func<RhinoDoc, Material, IO<Material>>> MaterialButtons { get; init; }
    public IO<Unit> Entered { get; init; } = IO.pure(unit);
    public IO<Unit> Left { get; init; } = IO.pure(unit);
    public Func<Seq<FileType>, Seq<FileType>> OutputTypes { get; init; } = identity;
    public Func<RenderContent, bool> Choosable { get; init; } = static _ => true;
    public Option<int> ConfirmationSeconds { get; init; }

    // --- [CHANNELS]

    internal Seq<RenderChannel> RenderChannels => toSeq((Channels + InitialChannel.ToSeq()).DistinctBy(static channel => channel.Id));

    internal Seq<Guid> SupportedChannels
        => RenderChannels.Bind(static channel => channel switch {
            RenderChannel.Standard => channel.Components.Map(RenderWindow.ChannelId),
            RenderChannel.Custom => Seq(channel.Id),
        }).Distinct();
}
