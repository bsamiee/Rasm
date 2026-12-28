using System.ComponentModel;
using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RENDERERS]

public sealed record RenderEngine(
    LocalizeStringPair Caption, TimeProvider Clock,
    [property: Description("Opens the renderer. What it acquires with `use` is released when the run ends")] Func<EngineStart, IO<RenderWork>> Open) {
    [Description("Channels it can fill beside color")]
    public Seq<RenderChannel> Channels { get; init; }

    [Description("Whether Rhino draws the line channels of a render window")]
    public bool HostWireframe { get; init; }
    public Option<RenderChannel> InitialChannel { get; init; }
    public Option<int> ConfirmationSeconds { get; init; }

    [Description("What the model is read with, told the host it is drawn for")]
    public Func<RenderTarget, QueuePolicy> Scene { get; init; } = QueuePolicy.Of;

    [Description("Whether history outlives a move from the first camera to the second")]
    public Func<CameraView, CameraView, bool> KeepsHistory { get; init; } = PassState.Overlap;
    public Option<ViewportMode> Viewport { get; init; }

    internal Fin<ViewportMode> ViewportMode => Viewport.ToFin(Fault.Of(RhinoReason.Missing, typeof(ViewportMode)));

    internal Seq<RenderChannel> RenderChannels => toSeq((Channels + InitialChannel.ToSeq()).DistinctBy(static channel => channel.Id));

    internal Seq<Guid> SupportedChannels => RenderChannels.Bind(static channel => channel.ComponentIds).Distinct();
}

public closed record RenderTarget {
    public sealed record Window(bool Preview) : RenderTarget {
        [Description("Where a part of a view goes. None for a whole picture")]
        public Option<RegionOutput> Region { get; init; }

        public Option<Size> Quiet { get; init; }

        [Description("Camera of the frame before this one in a shot")]
        public Option<CameraView> Previous { get; init; }
    }

    public sealed record Viewport(Guid Id, Option<DisplayPipelineAttributes> Attributes, bool ForCapture) : RenderTarget;
}

public sealed record EngineStart(RhinoDoc Document, RenderTarget Target, CameraView Camera, RenderFrame Frame, SceneQueue Scene) {
    [Description("Channels the host asked for that the renderer fills")]
    public Seq<RenderChannel> Channels { get; init; }

    [Description("Channels the host asked for that nobody fills")]
    public Seq<Guid> Unfilled { get; init; }
    public required Func<string, IO<Unit>> Status { get; init; }

    [Description("Draws again from the first pass without history")]
    public required IO<Unit> Restart { get; init; }

    public bool Fills(Guid channel) => Channels.Exists(held => held.Ids.Exists(id => id == channel));

    internal static (Seq<RenderChannel> Filled, Seq<Guid> Unfilled) Assigned(Seq<RenderChannel> declared, HashSet<Guid> requested, Option<RenderChannel> initial, bool hostWires) {
        HashSet<Guid> supported = toHashSet(declared.Add(RenderChannel.Rgba).Bind(static channel => channel.Ids));
        HashSet<Guid> wanted = initial.Fold(requested, static (ids, shown) => ids.TryAdd(shown.Id));
        Seq<RenderChannel> filled = toSeq((RenderChannel.Standards.Map(static RenderChannel (standard) => standard) + declared).DistinctBy(static channel => channel.Id))
            .Filter(channel => wanted.Contains(channel.Id) && !(hostWires && channel.Wireframe) && channel.CoveredBy(supported)).Strict();
        HashSet<Guid> covered = toHashSet(filled.Bind(static channel => channel.Ids)
            + RenderChannel.Standards.Filter(channel => hostWires && channel.Wireframe).Map(static channel => channel.Id));
        return (filled, toSeq(requested).Filter(id => !covered.Contains(id)).Strict());
    }
}

public sealed record RenderWork(
    [property: Description("Draws one area of a pass and answers the share of it that is done, 1 once more passes would change nothing, none where that is unknown. "
        + "A picture is as done as its least done area, and a capture waits for one that says so. Rhino's thread waits for the picture, so what is read there comes from `SceneQueue.Reads`")]
    Func<RenderPass, IO<Option<double>>> Pass) {
    public Option<int> Passes { get; init; }

    [Description("Largest area one call draws. A stop, a pause and a close wait for the call that runs")]
    public Option<Size> Area { get; init; }

    [Description("Runs a post effect once over each pass, in place of whenever Rhino asks")]
    public bool EffectsOncePerPass { get; init; }

    [Description("Whether the post effect of an id can run over the picture now")]
    public Option<Func<Guid, IO<bool>>> EffectReady { get; init; }

    [Description("Hears each change of the pause, the lock, the post effects and the limit")]
    public Option<Func<RenderControl, IO<Unit>>> Controlled { get; init; }

    // --- [VIEWPORT]

    public Option<Func<HudControl, HudGesture, IO<Unit>>> Clicked { get; init; }
    public Option<Func<DisplayPipelineAttributes, IO<Unit>>> Settings { get; init; }
    public Option<Func<DisplayPipeline, IO<Unit>>> Framebuffer { get; init; }

    [Description("Draws over the picture in a mode whose objects Rhino leaves out")]
    public Option<Func<DisplayPipeline, IO<Unit>>> Middleground { get; init; }

    [Description("Takes the meshes Rhino moves, in a mode that draws objects")]
    public Option<Func<Seq<(Mesh Mesh, Material Material)>, IO<Unit>>> DynamicMeshes { get; init; }

    [Description("Draws before the objects of a mode that draws them")]
    public Option<Func<DisplayPipeline, IO<Unit>>> BeforeObjects { get; init; }

    [Description("Draws after the objects of a mode that draws them")]
    public Option<Func<DisplayPipeline, IO<Unit>>> AfterObjects { get; init; }

    internal Fin<Unit> Valid(Option<bool> drawsObjects)
        => from sized in Fault.Unless(Passes.ForAll(static passes => passes > 0) && Area.ForAll(static area => area is { Width: > 0, Height: > 0 }), RhinoReason.OutOfRange, (Passes, Area))
           from reached in Fault.Unless(
               drawsObjects.ForAll(draws => draws ? Middleground.IsNone : DynamicMeshes.IsNone && BeforeObjects.IsNone && AfterObjects.IsNone),
               RhinoReason.Unsupported, (nameof(ViewportMode.DrawsObjects), drawsObjects))
           select unit;
}

// --- [PASSES]

public sealed record RenderPass(int Number, Rectangle Area, CameraView Camera) {
    [Description("Camera of the pass before. Without one, a denoiser forgets its history")]
    public Option<CameraView> Previous { get; init; }

    [Description("What changed since the pass before, in the area that opens a pass. Its Rhino objects live until the pass ends")]
    public SceneChanges Changes { get; init; } = SceneChanges.None;

    [Description("Instances that moved, and once more those that stopped. Any other stands as it did")]
    public HashMap<uint, InstanceMotion> Motions { get; init; }

    public bool Opens => Area.Location == System.Drawing.Point.Empty;

    public bool Closes => Area.Right == Camera.Pixels.Width && Area.Bottom == Camera.Pixels.Height;

    internal RenderPass In(Rectangle area) => (this with { Area = area }) switch {
        { Opens: true } opening => opening,
        var following => following with { Changes = SceneChanges.None, Motions = [] },
    };

    internal static Seq<Rectangle> Areas(Size size, Option<Size> largest) {
        Rectangle frame = new(System.Drawing.Point.Empty, size);
        return largest.Map(area => toSeq(from top in Enumerable.Sequence(0, size.Height - 1, area.Height)
                                         from left in Enumerable.Sequence(0, size.Width - 1, area.Width)
                                         select Rectangle.Intersect(frame, new Rectangle(new System.Drawing.Point(left, top), area))).Strict())
            .IfNone(Seq(frame));
    }
}

[Description("What a person or a program can set while a renderer runs")]
public sealed record RenderControl(
    bool Paused, [property: Description("Keeps the picture whatever changes in the model")] bool Locked, [property: Description("Whether post effects show")] bool Effects,
    [property: Description("Passes after which the picture is done")] Option<int> Limit);

public sealed record RenderProgress(Size Size, Instant Started, int Pass, Option<int> Limit, bool ForCapture = false) {
    public Option<uint> Frame { get; init; }
    public Option<string> Status { get; init; }
    public Option<Instant> PausedAt { get; init; }
    public Option<double> Done { get; init; }
    public bool Locked { get; init; }
    public bool Effects { get; init; } = true;
    public bool Failed { get; init; }

    internal double Portion { get; init; }
    internal int Restarts { get; init; }

    public RenderControl Control => new(PausedAt.IsSome, Locked, Effects, Limit);

    public bool Converged => Done.Exists(static done => done >= 1d);

    public bool Completed => Failed || (!Locked && Frame.IsSome && Pass > 0 && (Converged || Limit.Map(limit => Pass >= limit).IfNone(ForCapture && Done.IsNone)));

    public Option<double> Share => Done || Limit.Map(limit => limit switch { > 0 => double.Clamp((Pass + Portion) / limit, 0d, 1d), _ => 1d });

    [Description("Whether a pass can take what changes. A view without a size, or one that is locked, leaves it with the scene")]
    internal bool Listens => !Locked && Size is { Width: > 0, Height: > 0 };

    internal bool Rests => !Listens || PausedAt.IsSome || Completed;

    internal RenderProgress With(RenderControl control, Instant now)
        => this with {
            Started = PausedAt.Filter(_ => !control.Paused).Map(at => Started + (now - at)).IfNone(Started),
            PausedAt = control.Paused ? PausedAt | Some(now) : None,
            Locked = control.Locked,
            Effects = control.Effects,
            Limit = control.Limit.Filter(static limit => limit > 0),
        };

    internal RenderProgress Changed(Instant now) => this with { Started = now, PausedAt = None, Pass = 0, Portion = 0d, Done = None };

    internal RenderProgress Restarted(Instant now) => Changed(now) with { Restarts = Restarts + 1 };

    internal RenderProgress Resized(Size size, Instant now) => Restarted(now) with { Size = size, Frame = None };

    internal RenderProgress Passed(Option<double> done, uint frame) => this with { Pass = Pass + 1, Portion = 0d, Frame = Some(frame), Done = done.Map(static share => double.Clamp(share, 0d, 1d)) };
}
