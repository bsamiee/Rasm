using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Cameras;

public enum CameraLoop { Once, Repeat, PingPong }

public sealed record CameraPlaybackOptions(double FramesPerSecond) {
    public TimeProvider Clock { get; init; } = TimeProvider.System;

    public CameraLoop Loop { get; init; }

    public int StartFrame { get; init; }
}

public static class CameraPlayer {
    private const double MaximumFrameRate = (double)TimeSpan.TicksPerSecond / TimeSpan.TicksPerMillisecond;

    public static IO<Unit> Show(RhinoDoc doc, ViewportTarget target, CameraView camera, bool record = true)
        => Viewports.With(doc, target, row =>
            from shown in IO.lift(() => Fitted(doc, row, camera).Bind(view => Apply(doc, row, view, record)))
            from redraw in IO.lift(row.View.Redraw)
            select unit).OnMainThread;

    public static IO<Unit> Preview(RhinoDoc doc, ViewportTarget target, CameraTrack track, CameraPlaybackOptions playback,
        Func<int, IO<Unit>>? presented = null)
        => from valid in IO.lift(Fault.Unless(playback.FramesPerSecond is >= 1d and <= MaximumFrameRate
               && playback.StartFrame >= 0 && playback.StartFrame < track.Count, RhinoReason.OutOfRange, playback))
           from previewed in Viewports.With(doc, target, row => Preview(doc, row, track, playback, presented)).OnMainThread
           select unit;

    private static IO<Unit> Preview(RhinoDoc doc, ViewportRef row, CameraTrack track, CameraPlaybackOptions playback,
        Func<int, IO<Unit>>? presented)
        => (from valid in IO.lift(Available(row))
            let id = row.Viewport.Id
            let serial = row.View.RuntimeSerialNumber
            from info in use(() => new ViewInfo(row.Viewport))
            from opening in use(() => new ViewportInfo(row.Viewport))
            from captured in IO.lift(() => { opening.TargetPoint = row.Viewport.CameraTarget; })
            let focus = FocalBlur.Of(info)
            from dynamicView in use(() => new RhinoViewDynamicChange(row.View))
            from current in IO.lift(() => Ref((Index: -1, Counter: row.Viewport.ChangeCounter)))
            let interval = TimeSpan.FromSeconds(1d / playback.FramesPerSecond)
            from started in IO.lift(playback.Clock.GetTimestamp)
            let tick = (from previous in atomicIO(() => current.Value)
                        from now in IO.lift(() => playback.Clock.GetElapsedTime(started))
                        let step = long.CreateSaturating(now.TotalSeconds * playback.FramesPerSecond) + (double)playback.StartFrame
                        let index = Index(step, track.Count, playback.Loop)
                        let active = Owns(doc, row, serial, id, previous.Counter)
                            && RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && doc.Views.ActiveView?.ActiveViewportID == id
                        from shown in when(active && index != previous.Index,
                            from frame in IO.lift(() => track.Frame(index).Bind(view => Fitted(doc, row, view))
                                .Bind(view => Apply(doc, row, view with { Blur = view.Blur || Some(focus) }, record: false)))
                            from kept in current.Exchange(_ => (index, row.Viewport.ChangeCounter))
                            from redraw in IO.lift(row.View.Redraw)
                            from notified in presented?.Invoke(index) ?? unitIO
                            select unit).As()
                        select active && (playback.Loop != CameraLoop.Once || step < track.Count)).Uninterrupted
            let restore = from previous in atomicIO(() => current.Value)
                          from restored in when(previous.Index >= 0 && Owns(doc, row, serial, id, previous.Counter),
                              IO.lift(() => Applied(doc, row, opening, record: false).Map(_ => { focus.Write(info); return unit; }))
                                  >> IO.lift(row.View.Redraw)).As()
                          select unit
            from ended in tick.OnMainThread.Bind(next => when(next,
                (Wait(playback.Clock, interval) >> tick.OnMainThread).RepeatUntil(static live => !live).Map(unit)).As())
                .Ensuring(restore.OnMainThread)
            select unit).Bracket();

    internal static IO<Unit> Wait(TimeProvider clock, TimeSpan interval)
        => Session.Waited(async token => {
            await Task.Delay(interval, clock, token).ConfigureAwait(false);
            return unit;
        });

    private static int Index(double step, int count, CameraLoop loop)
        => (count, loop) switch {
            (1, _) => 0,
            (_, CameraLoop.Repeat) => (int)(step % count),
            (_, CameraLoop.PingPong) => count - 1 - (int)double.Abs(step % (2d * (count - 1)) - (count - 1)),
            _ => int.Min(int.CreateSaturating(step), count - 1),
        };

    private static bool Owns(RhinoDoc doc, ViewportRef row, uint serial, Guid id, uint counter)
        => !doc.IsClosing && RhinoView.FromRuntimeSerialNumber(serial) is not null && row.Viewport.Id == id
           && row.Viewport.ChangeCounter == counter && !row.ProjectionLocked;

    private static Fin<Unit> Available(ViewportRef row)
        => Fault.Unless(row.View is not RhinoPageView && !row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Id);

    private static Fin<CameraView> Fitted(RhinoDoc doc, ViewportRef row, CameraView camera)
        => camera.In(Viewports.Units(doc, row.Viewport)).Sized(row.Viewport.Size);

    internal static Fin<Unit> Apply(RhinoDoc doc, ViewportRef row, CameraView view, bool record)
        => Available(row).Bind(_ => {
            using ViewportInfo projection = new(row.Viewport);
            return view.Projected(projection).Bind(_ => Applied(doc, row, projection, record))
                .Map(_ => view.Blur.Iter(blur => CameraView.Focus(row.Viewport, blur)));
        });

    private static unsafe Fin<Unit> Applied(RhinoDoc doc, ViewportRef row, ViewportInfo projection, bool record)
        => Native.Available
            ? HostNative.rhino_viewport_camera_set(doc.RuntimeSerialNumber, row.Viewport.Id, (void*)Interop.NativeNonConstPointer(projection), record)
                .ToFin(row.Viewport.Id, unit)
            : CameraPose.Applied(row.Viewport, projection);
}
