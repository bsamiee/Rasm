using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A display mode a renderer draws viewports in, registered under its id")]
public sealed record ViewportMode(Guid Id) {
    public bool OpenGl { get; init; }
    public bool FastDraw { get; init; }
    public DisplayTechnology Technology { get; init; } = DisplayTechnology.None;
    public HudParts Hud { get; init; } = HudParts.All;
    public bool CaptureProgress { get; init; } = true;

    [Description("Whether Rhino still draws the objects, and tells the renderer before and after")]
    public bool DrawsObjects { get; init; }
}

[Flags]
public enum HudParts {
    None = (int)rhino_realtime_hud_flags.none,
    Shown = (int)rhino_realtime_hud_flags.shown,
    Controls = (int)rhino_realtime_hud_flags.controls,
    Passes = (int)rhino_realtime_hud_flags.passes,
    MaximumPasses = (int)rhino_realtime_hud_flags.maximum_passes,
    MaximumPassesEdit = (int)rhino_realtime_hud_flags.maximum_passes_edit,
    StatusText = (int)rhino_realtime_hud_flags.status_text,
    PostEffects = (int)rhino_realtime_hud_flags.post_effects,
    All = Shown | Controls | Passes | MaximumPasses | MaximumPassesEdit | StatusText | PostEffects,
}

public enum HudControl {
    All = (int)rhino_realtime_status_bar_component.all,
    Play = (int)rhino_realtime_status_bar_component.play,
    Pause = (int)rhino_realtime_status_bar_component.pause,
    Stop = (int)rhino_realtime_status_bar_component.stop,
    Lock = (int)rhino_realtime_status_bar_component.@lock,
    Unlock = (int)rhino_realtime_status_bar_component.unlock,
    ProductName = (int)rhino_realtime_status_bar_component.product_name,
    StatusText = (int)rhino_realtime_status_bar_component.status_text,
    Time = (int)rhino_realtime_status_bar_component.time,
    PassAmount = (int)rhino_realtime_status_bar_component.pass_amount,
    PostEffectsOn = (int)rhino_realtime_status_bar_component.post_effects_on,
    PostEffectsOff = (int)rhino_realtime_status_bar_component.post_effects_off,
}

public enum HudGesture {
    Left = (int)rhino_realtime_mouse_click.left,
    Right = (int)rhino_realtime_mouse_click.right,
    Double = (int)rhino_realtime_mouse_click.@double,
}

internal sealed unsafe class NativeViewportMode<TEngine> where TEngine : IDefined<RenderEngine> {
    private readonly Ref<(Option<rhino_handle> Mode, HashMap<uint, (ViewportRenderer<TEngine> Renderer, Option<Seq<(Mesh Mesh, Material Material)>> Batch)> Instances)> _state =
        Ref((Option<rhino_handle>.None, HashMap<uint, (ViewportRenderer<TEngine>, Option<Seq<(Mesh, Material)>>)>()));

    internal IO<Unit> Register(ViewportMode viewport)
        => NativeViewportHost.Register(TEngine.Definition.Caption.Local, viewport, raised => Session.Run(Raised(raised)).Map(static _ => rhino_status.done)).Bind(mode =>
            Scopes.Acquired(_state.Exchange(state => (Some(mode), state.Instances)), _ => _state.Exchange(static _ => (None, []))
                .Bind(static prior => Calls.Each(toSeq(prior.Instances.Values).Map(static held =>
                    held.Batch.Traverse(Disposed).As().Ensuring(held.Renderer.Stopped))).Map(unit))).Map(unit));

    private IO<Unit> Raised(rhino_realtime_event raised)
        => from kind in IO.lift(Conversions.Known(raised.kind))
           from instance in kind is rhino_realtime_event_kind.start or rhino_realtime_event_kind.dynamic_mesh
               ? IO.pure(Option<ViewportRenderer<TEngine>>.None)
               : _state.Exchange(state => (state.Mode, kind is rhino_realtime_event_kind.stop
                   ? state.Instances.Remove(raised.instance)
                   : state.Instances.TrySetItem(raised.instance, held => (held.Renderer, Conversions.Present(kind is rhino_realtime_event_kind.dynamic_meshes, Seq<(Mesh, Material)>())))))
                   .Bind(prior => prior.Instances.Find(raised.instance).Traverse(held => Flushed(held, kind is rhino_realtime_event_kind.stop)).As()).Uninterrupted
           let running = IO.lift(Conversions.Required(instance, subject: raised.instance))
           from handled in kind switch {
               rhino_realtime_event_kind.start => Opened(raised),
               rhino_realtime_event_kind.stop => running.Map(unit),
               rhino_realtime_event_kind.dynamic_meshes => unitIO,
               rhino_realtime_event_kind.dynamic_mesh => Copied(raised),
               rhino_realtime_event_kind.resize => running.Bind(renderer => renderer.Resized(new Size(raised.width, raised.height))
                   .Bind(accepted => IO.lift(Fault.Unless(accepted, RhinoReason.Declined, raised.instance)))),
               rhino_realtime_event_kind.settings => running.Bind(renderer => DisplayModes.With(raised.mode, mode => renderer.Hooked(static work => work.Settings, mode.DisplayAttributes))),
               rhino_realtime_event_kind.frame_buffer => running.Bind(renderer => renderer.Hooked(static work => work.Framebuffer, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.before_objects => running.Bind(renderer => renderer.Hooked(static work => work.BeforeObjects, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.after_objects => running.Bind(renderer => renderer.Hooked(static work => work.AfterObjects, Native.Pipeline((nint)raised.pipeline))),
               rhino_realtime_event_kind.status_bar =>
                   running.Bind(renderer => renderer.Clicked((HudControl)raised.component, (HudGesture)raised.click)),
               rhino_realtime_event_kind.maximum_passes => running.Bind(renderer => renderer.Steered(held => held with { Limit = Some(raised.maximum_passes) })),
               rhino_realtime_event_kind.paused => running.Bind(renderer => renderer.Steered(held => held with { Paused = raised.enabled })),
               rhino_realtime_event_kind.locked => running.Bind(renderer => renderer.Steered(held => held with { Locked = raised.enabled })),
               rhino_realtime_event_kind.post_effects => running.Bind(renderer => renderer.Steered(held => held with { Effects = raised.enabled })),
           }
           select unit;

    private IO<Unit> Opened(rhino_realtime_event raised)
        => from doc in IO.lift(Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(raised.document), subject: raised.document))
           from mode in IO.lift(Conversions.Required(_state.Value.Mode, subject: typeof(TEngine)))
           from window in IO.lift(Conversions.Required(RenderWindow.FromSessionId(raised.session), subject: raised.session))
           from description in Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(raised.mode)))
           let renderer = new ViewportRenderer<TEngine>()
           from started in renderer.Started(
               new RenderTarget.Viewport(raised.viewport_id, description.Map(static held => held.DisplayAttributes), raised.for_capture),
               new Size(raised.width, raised.height),
               doc,
               window,
               Camera(raised),
               Conversions.Present(raised.maximum_passes > 0, raised.maximum_passes),
               Some<Func<RenderProgress, IO<Unit>>>(_ => MainLoop.Post(Shown(renderer, mode, raised.instance))))
           from added in _state.Exchange(state => (state.Mode, state.Instances.Add(raised.instance, (renderer, None))))
               .Bind(_ => Shown(renderer, mode, raised.instance))
               | @catch(error => IO.fail<Unit>(error).Ensuring(renderer.Stopped))
           select unit;

    private static IO<Unit> Shown(ViewportRenderer<TEngine> renderer, rhino_handle mode, uint instance)
        => IO.lift(() => renderer.Running).Bind(running => running.Traverse(progress => NativeViewportHost.Show(mode, instance, progress)).As().Map(unit));

    private static IO<(ViewInfo View, ViewportInfo Viewport)> Camera(rhino_realtime_event raised)
        => from view in use(static () => new ViewInfo())
           from viewport in use(static () => new ViewportInfo())
           from posed in IO.lift(() => NativeViewportHost.Copied(raised.instance, raised.view->viewport, Interop.NativeNonConstPointer(view.Viewport), view))
           from framed in IO.lift(() => NativeViewportHost.Copied(raised.instance, raised.viewport, Interop.NativeNonConstPointer(viewport), viewport))
           from focused in IO.lift(() => ignore((view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount)
               = ((ViewInfoFocalBlurModes)raised.view->blur, raised.view->blur_distance, raised.view->blur_aperture, raised.view->blur_jitter, raised.view->blur_samples)))
           select (view, viewport);

    private IO<Unit> Copied(rhino_realtime_event raised)
        => (from mesh in use(static () => new Mesh())
            from material in use(static () => new Material())
            from shaped in IO.lift(() => NativeViewportHost.Copied(raised.instance, raised.mesh, Interop.NativeGeometryNonConstPointer(mesh), mesh))
            from painted in IO.lift(() => NativeViewportHost.Copied(raised.instance, raised.material, Native.NonConstPointer(material), material))
            from stored in _state.Exchange(state => (state.Mode, state.Instances.SetItem(raised.instance,
                held => (held.Renderer, Some(held.Batch.IfNone(Seq<(Mesh, Material)>()).Add((mesh, material)))))))
            select unit).BracketFail().Uninterrupted;

    private static IO<ViewportRenderer<TEngine>> Flushed((ViewportRenderer<TEngine> Renderer, Option<Seq<(Mesh Mesh, Material Material)>> Batch) held, bool stopping)
        => held.Batch.Traverse(batch => IO.pure(batch).Using(rows => held.Renderer.Hooked(static work => work.DynamicMeshes, rows), Disposed)).As()
            .Ensuring(stopping ? held.Renderer.Stopped : unitIO)
            .Map(_ => held.Renderer);

    private static IO<Unit> Disposed(Seq<(Mesh Mesh, Material Material)> batch) => Calls.Each(batch.Bind(static row => Seq(IO.lift(row.Mesh.Dispose), IO.lift(row.Material.Dispose)))).Map(unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class NativeViewportHost {
    internal static IO<rhino_handle> Register(string name, ViewportMode mode, Func<rhino_realtime_event, Fin<rhino_status>> raised)
        => Native.Register(mode.Id, raised, (session, context, handle) => Native.Sent(name, text => {
            rhino_realtime_mode registered = new() {
                id = mode.Id,
                name = text,
                hud = (rhino_realtime_hud_flags)mode.Hud,
                fast_draw = mode.FastDraw,
                capture_progress = mode.CaptureProgress,
            };
            return RenderNative.rhino_realtime_mode_register(session, &registered, new() { on = &Raised, released = &Native.Released, context = context }, handle);
        }));

    internal static IO<Unit> Show(rhino_handle mode, uint instance, RenderProgress progress)
        => Native.Call<byte>(instance, (native, _) => Native.Sent(Conversions.Unset(progress.Status), status => {
            rhino_realtime_state state = new() {
                status = status,
                progress = progress.Share.IfNone(0d),
                pass = progress.Pass,
                maximum_passes = Conversions.Unset(progress.Limit),
                frame = progress.Frame.IfNone(0u),
                started = progress.Started.ToUnixTimeMilliseconds(),
                completed = progress.Completed,
                frame_available = progress.Frame.IsSome,
                paused = progress.PausedAt.IsSome,
                locked = progress.Locked,
                post_effects = progress.Effects,
            };
            return RenderNative.rhino_realtime_state_set(native, mode, instance, &state);
        })).Map(static _ => unit);

    internal static Fin<Unit> Copied(uint instance, void* source, nint copy, object owner)
        => Native.Value<byte>(instance, _ => RenderNative.rhino_realtime_copy((ON_Object*)source, (ON_Object*)copy), owner).Map(static _ => unit);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_realtime_event* raised)
        => Native.Dispatch<Func<rhino_realtime_event, Fin<rhino_status>>>(context, send => send(*raised));
}
