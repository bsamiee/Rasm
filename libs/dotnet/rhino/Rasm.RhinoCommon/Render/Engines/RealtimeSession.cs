using System.Drawing;
using System.Runtime.CompilerServices;
using NodaTime;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RealtimeDefinition(string Product, TimeProvider Clock) {
    public bool OpenGl { get; init; }
    public bool FastDraw { get; init; }
    public DisplayTechnology Technology { get; init; } = DisplayTechnology.None;
    public FeedPolicy Feed { get; init; } = FeedPolicy.Viewport;
    public HashSet<HudPart> Hud { get; init; } = toHashSet(HudPart.Items);
    public bool CaptureProgress { get; init; } = true;
    public bool DynamicMeshes { get; init; }
    public Seq<RenderChannel> Channels { get; init; } = RenderChannel.Standards.Map(static RenderChannel (standard) => standard);
}

public sealed record RealtimeTarget(Size Size, bool ForCapture, RenderWindow Window);

public sealed record RealtimeStart(RealtimeTarget Target, RhinoDoc Document, ViewInfo View, ViewportInfo Viewport, SceneFeed Feed, ChannelPlan Channels, Func<RealtimeReport, IO<Unit>> Report);

public closed record RealtimeControl {
    public sealed record Pause(bool Paused) : RealtimeControl;

    public sealed record Lock(bool Locked) : RealtimeControl;

    public sealed record Effects(bool Shown) : RealtimeControl;

    public sealed record Limit(Option<int> Passes) : RealtimeControl;
}

public sealed record RealtimeSession(RealtimeTarget Target, Instant Started, int Pass, Option<int> Limit) {
    public Option<uint> Frame { get; init; }
    public Option<string> Status { get; init; }
    public Option<Instant> PausedAt { get; init; }
    public bool Locked { get; init; }
    public bool Effects { get; init; } = true;
    public bool Converged { get; init; }

    public bool Completed => !Locked && Frame.IsSome && (Converged || Limit.Map(limit => Pass >= limit).IfNone(Target.ForCapture));

    public Option<double> Progress => Converged ? Some(1d) : Limit.Map(limit => limit switch { > 0 => double.Clamp((double)Pass / limit, 0d, 1d), _ => 1d });

    public RealtimeSession With(RealtimeControl control, Instant now)
        => control switch {
            RealtimeControl.Pause { Paused: false } => PausedAt.Map(at => this with { Started = Started + (now - at), PausedAt = None }).IfNone(this),
            RealtimeControl.Pause => this with { PausedAt = PausedAt | Some(now) },
            RealtimeControl.Lock { Locked: var locked } => this with { Locked = locked },
            RealtimeControl.Effects { Shown: var shown } => this with { Effects = shown },
            RealtimeControl.Limit { Passes: var passes } => this with { Limit = passes.Filter(static limit => limit > 0) },
        };

    internal RealtimeSession Restarted(Instant now) => this with { Started = now, PausedAt = PausedAt.Map(_ => now), Pass = 0, Frame = None, Converged = false };
}

public closed record RealtimeReport {
    public sealed record Pass(int Number, ViewInfo View) : RealtimeReport;

    public sealed record Converged : RealtimeReport;

    public sealed record Reset : RealtimeReport;

    public sealed record Status(Option<string> Text) : RealtimeReport;
}

public sealed record RealtimeWork(IO<Unit> Stop) {
    public Option<IO<Unit>> Wake { get; init; }
    public Option<Func<RealtimeTarget, IO<Unit>>> Resize { get; init; }
    public Option<Func<HudEvent, IO<Unit>>> Hud { get; init; }
    public Option<Func<DisplayPipelineAttributes, IO<Unit>>> Settings { get; init; }
    public Option<Func<DisplayPipeline, IO<Unit>>> Framebuffer { get; init; }
    public Option<Func<DisplayPipeline, IO<Unit>>> Middleground { get; init; }
    public Option<Func<Seq<(Mesh Mesh, Material Material)>, IO<Unit>>> DynamicMeshes { get; init; }
    public Option<Func<DisplayPipeline, IO<Unit>>> BeforeObjects { get; init; }
    public Option<Func<DisplayPipeline, IO<Unit>>> AfterObjects { get; init; }
}

[SmartEnum]
public sealed partial class HudPart {
    public static readonly HudPart Shown = new(rhino_realtime_hud_flags.shown, static _ => true);
    public static readonly HudPart Controls = new(rhino_realtime_hud_flags.controls, static _ => true);
    public static readonly HudPart Passes = new(rhino_realtime_hud_flags.passes, static running => running.IsSome);
    public static readonly HudPart MaximumPasses = new(rhino_realtime_hud_flags.maximum_passes, static running => running.Exists(static session => session.Limit.IsSome));
    public static readonly HudPart MaximumPassesEdit = new(rhino_realtime_hud_flags.maximum_passes_edit, static running => running.Exists(static session => session.Limit.IsSome));
    public static readonly HudPart StatusText = new(rhino_realtime_hud_flags.status_text, static running => running.Exists(static session => session.Status.IsSome));
    public static readonly HudPart PostEffects = new(rhino_realtime_hud_flags.post_effects, static _ => true);

    internal rhino_realtime_hud_flags Flag { get; }
    internal Func<Option<RealtimeSession>, bool> Visible { get; }
}

[SmartEnum]
public sealed partial class HudGesture {
    public static readonly HudGesture Left = new(rhino_realtime_mouse_click.left, static control => control.LeftClicked);
    public static readonly HudGesture Right = new(rhino_realtime_mouse_click.right, static control => control.RightClicked);
    public static readonly HudGesture Double = new(rhino_realtime_mouse_click.@double, static control => control.DoubleClicked);

    internal rhino_realtime_mouse_click Click { get; }
    internal Func<HudControl, Func<RealtimeDisplayMode, HostEvent<EventArgs>>> Of { get; }
}

[SmartEnum]
public sealed partial class HudControl {
    public static readonly HudControl Play = new(
        rhino_realtime_status_bar_component.play,
        static mode => Hud(handler => mode.HudPlayButtonLeftClicked += handler, handler => mode.HudPlayButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudPlayButtonRightClicked += handler, handler => mode.HudPlayButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudPlayButtonDoubleClicked += handler, handler => mode.HudPlayButtonDoubleClicked -= handler),
        act: new RealtimeControl.Pause(Paused: false));
    public static readonly HudControl Pause = new(
        rhino_realtime_status_bar_component.pause,
        static mode => Hud(handler => mode.HudPauseButtonLeftClicked += handler, handler => mode.HudPauseButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudPauseButtonRightClicked += handler, handler => mode.HudPauseButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudPauseButtonDoubleClicked += handler, handler => mode.HudPauseButtonDoubleClicked -= handler),
        act: new RealtimeControl.Pause(Paused: true));
    public static readonly HudControl Lock = new(
        rhino_realtime_status_bar_component.@lock,
        static mode => Hud(handler => mode.HudLockButtonLeftClicked += handler, handler => mode.HudLockButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudLockButtonRightClicked += handler, handler => mode.HudLockButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudLockButtonDoubleClicked += handler, handler => mode.HudLockButtonDoubleClicked -= handler),
        act: new RealtimeControl.Lock(Locked: true));
    public static readonly HudControl Unlock = new(
        rhino_realtime_status_bar_component.unlock,
        static mode => Hud(handler => mode.HudUnlockButtonLeftClicked += handler, handler => mode.HudUnlockButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudUnlockButtonRightClicked += handler, handler => mode.HudUnlockButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudUnlockButtonDoubleClicked += handler, handler => mode.HudUnlockButtonDoubleClicked -= handler),
        act: new RealtimeControl.Lock(Locked: false));
    public static readonly HudControl ProductName = new(
        rhino_realtime_status_bar_component.product_name,
        static mode => Hud(handler => mode.HudProductNameLeftClicked += handler, handler => mode.HudProductNameLeftClicked -= handler),
        static mode => Hud(handler => mode.HudProductNameRightClicked += handler, handler => mode.HudProductNameRightClicked -= handler),
        static mode => Hud(handler => mode.HudProductNameDoubleClicked += handler, handler => mode.HudProductNameDoubleClicked -= handler),
        act: None);
    public static readonly HudControl StatusText = new(
        rhino_realtime_status_bar_component.status_text,
        static mode => Hud(handler => mode.HudStatusTextLeftClicked += handler, handler => mode.HudStatusTextLeftClicked -= handler),
        static mode => Hud(handler => mode.HudStatusTextRightClicked += handler, handler => mode.HudStatusTextRightClicked -= handler),
        static mode => Hud(handler => mode.HudStatusTextDoubleClicked += handler, handler => mode.HudStatusTextDoubleClicked -= handler),
        act: None);
    public static readonly HudControl Time = new(
        rhino_realtime_status_bar_component.time,
        static mode => Hud(handler => mode.HudTimeLeftClicked += handler, handler => mode.HudTimeLeftClicked -= handler),
        static mode => Hud(handler => mode.HudTimeRightClicked += handler, handler => mode.HudTimeRightClicked -= handler),
        static mode => Hud(handler => mode.HudTimeDoubleClicked += handler, handler => mode.HudTimeDoubleClicked -= handler),
        act: None);
    public static readonly HudControl PostEffectsOn = new(
        rhino_realtime_status_bar_component.post_effects_on,
        static mode => Hud(handler => mode.HudPostEffectsOnButtonLeftClicked += handler, handler => mode.HudPostEffectsOnButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudPostEffectsOnButtonRightClicked += handler, handler => mode.HudPostEffectsOnButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudPostEffectsOnButtonDoubleClicked += handler, handler => mode.HudPostEffectsOnButtonDoubleClicked -= handler),
        act: None);
    public static readonly HudControl PostEffectsOff = new(
        rhino_realtime_status_bar_component.post_effects_off,
        static mode => Hud(handler => mode.HudPostEffectsOffButtonLeftClicked += handler, handler => mode.HudPostEffectsOffButtonLeftClicked -= handler),
        static mode => Hud(handler => mode.HudPostEffectsOffButtonRightClicked += handler, handler => mode.HudPostEffectsOffButtonRightClicked -= handler),
        static mode => Hud(handler => mode.HudPostEffectsOffButtonDoubleClicked += handler, handler => mode.HudPostEffectsOffButtonDoubleClicked -= handler),
        act: None);

    internal rhino_realtime_status_bar_component Component { get; }
    internal Func<RealtimeDisplayMode, HostEvent<EventArgs>> LeftClicked { get; }
    internal Func<RealtimeDisplayMode, HostEvent<EventArgs>> RightClicked { get; }
    internal Func<RealtimeDisplayMode, HostEvent<EventArgs>> DoubleClicked { get; }
    internal Option<RealtimeControl> Act { get; }

    private static HostEvent<EventArgs> Hud(Action<EventHandler> add, Action<EventHandler> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static deliver => (_, args) => deliver(args), label);
}

public closed record HudEvent {
    public sealed record Clicked(HudControl Control, HudGesture Gesture) : HudEvent;

    public sealed record MaxPassesEdited(int MaxPasses) : HudEvent;
}
